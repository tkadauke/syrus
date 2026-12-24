# The escalation ladder for a failure: a declared, ordered list of rungs, one
# table entry per Problem code. A persisted RepairLadderCursor (one row per
# ladder scope) says how many rungs are used, so the position survives a
# changed classification, a provider switch or a reconciler restart.
#
# Modelled in formal/SyrusModel/RepairLadder.lean (ladder_terminates,
# no_rung_repeats, ends_in_success_or_break_glass, held_only_after_break_glass,
# per_problem_scope_bounded, wait_time_bound, composed_failure_bound).
#
# A rung is parameterised by the repair operation it performs and a variant
# that tells two uses of one operation apart, so "a different operation" is a
# fact about the table rather than about prose. The reconciler runs
# `reconciler` rungs; an `operator` rung needs the operator's consent; the last
# rung is always break glass.
#
# A Problem code without its own entry climbs DEFAULT. This is the table the
# per-classification retry budgets (3, 8 outage, 20 worker_died) used to
# spread over constants.
class RepairLadder
  AUTOMATIC_OPERATIONS = %i[
    retry_step retry_from_source rerun_graders repair_ci switch_provider resume_session
    rebase rebuild_train release_lock reconcile hold deploy_fix
  ].freeze
  OPERATOR_OPERATIONS = %i[
    new_attempt override_gate abandon fix_config rebuild_train recheck_external hold retry_step
    close_no_change resolve_divergence rebase eject_member release_lock override_placement
    break_glass
  ].freeze

  ACTORS = %i[reconciler operator].freeze

  Rung = Data.define(:operation, :variant, :actor, :consent, :kind) do
    def self.automatic(operation, variant: 1)
      new(operation: operation, variant: variant, actor: :reconciler, consent: false, kind: :repair)
    end

    def self.operator(operation, variant: 1)
      new(operation: operation, variant: variant, actor: :operator, consent: true, kind: :repair)
    end

    def self.break_glass
      new(operation: :break_glass, variant: 1, actor: :operator, consent: true, kind: :break_glass)
    end

    # Rungs are compared by operation and variant: that identity is what
    # no_rung_repeats is about.
    def identity = [ operation, variant ]

    def break_glass? = kind == :break_glass

    # RepairLadder.lean `mayRun`: an operator rung does not run without consent.
    def reconciler_may_run?(consented: false)
      actor == :reconciler || (consent && consented)
    end
  end

  class InvalidLadder < StandardError; end

  attr_reader :code, :rungs

  def initialize(code, rungs)
    @code = code.to_s
    @rungs = rungs.freeze
    validate!
    freeze
  end

  # Rungs the reconciler runs before the first operator rung. A cursor admits
  # an automatic attempt only while it is below this: it is the number the
  # retry budget constants used to be.
  def automatic_limit
    rungs.take_while { |rung| rung.actor == :reconciler && !rung.break_glass? }.size
  end

  def length = rungs.size

  def rung_at(index) = rungs[index]

  def operations = rungs.map(&:operation)

  # `index` rungs are used and no rung is left to try.
  def exhausted?(index) = index >= length

  # Held: every rung is used, break glass last. RepairLadder.lean `Held`.
  def held?(index) = exhausted?(index)

  def self.retries(count, operation: :retry_step)
    Array.new(count) { |i| Rung.automatic(operation, variant: i + 1) }
  end

  def self.build(code, automatic_rungs)
    new(code, automatic_rungs + [ Rung.operator(:new_attempt), Rung.break_glass ])
  end

  WORKER_DIED_RETRIES = 20
  OUTAGE_RETRIES = 8
  DEFAULT_RETRIES = 3

  OUTAGE_CODES = %w[github_api_transient provider_transient prepare_network_transient].freeze
  WORKER_DIED_CODE = "worker_died".freeze

  # Seconds a single WAIT may hold a cursor; RepairLadder.lean `waitSeconds`.
  WAIT_CAP = 1.hour
  # Waits one cursor admits before a wait charges its rung; `maxWaits`.
  MAX_WAITS = 10

  def self.for(code)
    TABLE.fetch(code.to_s) { DEFAULT }
  end

  # The retry budget of a Problem code: the automatic rungs it declares.
  def self.automatic_limit_for(code) = self.for(code).automatic_limit

  # RepairLadder.lean `waitSeconds`: a wait is clamped to the cap.
  def self.clamp_wait(seconds)
    [ seconds.to_f, WAIT_CAP.to_f ].min
  end

  # Which merge-train failure rung the attempt-th retry of a failure uses. The
  # repository's `merge_train.failure_policy` is a ladder of rung names, one per
  # attempt; the attempt budget (the automatic limit of the failure's Problem)
  # bounds it, and the instance default is bound by it too -- without that
  # gate an instance default that preserves a train would preserve it forever.
  # `value` facts may be lazy.
  def self.merge_train_rung_name(config_determined:, ladder:, instance_default:, attempt_number:, retry_budget_limit:,
                                 implemented: MergeTrainFailurePolicy::IMPLEMENTED_RUNGS.keys, fallback: "restart")
    value = ->(fact) { fact.respond_to?(:call) ? fact.call : fact }
    return fallback unless value.call(config_determined)

    attempt_number = attempt_number.to_i
    retry_budget_limit = value.call(retry_budget_limit)
    return fallback if attempt_number < 1 || attempt_number > retry_budget_limit

    rung_names = value.call(ladder)
    return value.call(instance_default) if rung_names.blank?

    Array(rung_names)
      .drop(attempt_number - 1)
      .first(retry_budget_limit - attempt_number + 1)
      .find { |name| implemented.include?(name.to_s) }
      .to_s
      .presence || fallback
  end

  private

  def validate!
    raise InvalidLadder, "#{code}: a ladder needs rungs" if rungs.empty?
    raise InvalidLadder, "#{code}: the last rung must be break glass" unless rungs.last.break_glass?
    raise InvalidLadder, "#{code}: only the last rung may be break glass" if rungs[0...-1].any?(&:break_glass?)
    raise InvalidLadder, "#{code}: a rung repeats an operation variant" unless rungs.map(&:identity).uniq.size == rungs.size

    rungs.each do |rung|
      vocabulary = rung.actor == :reconciler ? AUTOMATIC_OPERATIONS : OPERATOR_OPERATIONS
      raise InvalidLadder, "#{code}: #{rung.operation} is not a #{rung.actor} operation" unless vocabulary.include?(rung.operation)
      raise InvalidLadder, "#{code}: an operator rung needs consent" if rung.actor == :operator && !rung.consent
    end
    first_operator = rungs.index { |rung| rung.actor == :operator }
    return unless first_operator && rungs[first_operator..].any? { |rung| rung.actor == :reconciler }

    raise InvalidLadder, "#{code}: automatic rungs must precede operator rungs"
  end

  # Declared last: building a ladder validates it.
  TABLE = {
    WORKER_DIED_CODE => build(WORKER_DIED_CODE, retries(WORKER_DIED_RETRIES))
  }.merge(
    OUTAGE_CODES.index_with { |code| build(code, retries(OUTAGE_RETRIES)) }
  ).freeze

  DEFAULT = build("default", retries(DEFAULT_RETRIES))
end
