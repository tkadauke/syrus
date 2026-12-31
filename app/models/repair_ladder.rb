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

  # A temporary blocker returns a waiting plan. Only an infeasible operation
  # returns nil, allowing selection to continue to the next rung.
  def select_rung(start)
    rungs.each_with_index.drop(start).each do |rung, index|
      return [ rung, index, nil ] unless rung.reconciler_may_run?

      candidate = yield rung
      return [ rung, index, candidate ] if candidate
    end
    nil
  end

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

  OUTAGE_CODES = %w[github_api_transient provider_transient prepare_network_transient storage_unavailable].freeze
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

  # Terminal recovery has narrower operations than the outer retry ceilings
  # (which also cover live, in-place step retries).
  def self.scenario(code)
    SCENARIOS.fetch(code.to_s) { self.for(code) }
  end

  def self.sequence(codes, automatic, decision = nil)
    codes.index_with do |code|
      rungs = automatic.each_with_index.map { |op, i| Rung.automatic(op, variant: automatic.take(i).count(op) + 1) }
      rungs << Rung.operator(decision) if decision
      new(code, rungs << Rung.break_glass)
    end
  end

  SCENARIOS = [
    sequence(%w[worker_died timeout], %i[retry_step retry_from_source], :new_attempt),
    sequence(%w[agent_resume_unavailable git_transport_transient], %i[retry_step retry_from_source]),
    sequence(%w[missing_required_tool_call], %i[retry_step retry_from_source], :override_gate),
    sequence(%w[no_changes_produced], %i[retry_step], :close_no_change),
    sequence(%w[coworker_memory_persistence_failed base_moved], %i[retry_step]),
    sequence(%w[review_execution_unavailable], %i[retry_step], :override_gate),
    sequence(%w[grader_infra], %i[rerun_graders retry_from_source]),
    sequence(%w[workspace_lost workspace_recovery_failed workspace_checkout_invalid git_state_corrupt], %i[retry_from_source], :new_attempt),
    sequence(%w[required_commit_unavailable], %i[retry_from_source], :rebuild_train),
    sequence(%w[handoff_fix_missing], %i[retry_from_source], :rebase),
    sequence(%w[grader_timeout_repeated], %i[rerun_graders rerun_graders], :override_gate),
    sequence(%w[grader_fanout_empty], %i[rerun_graders]),
    sequence(%w[source_snapshot_metadata_invalid source_snapshot_base_ref_unavailable], %i[retry_from_source rerun_graders], :new_attempt),
    sequence(%w[landing_base_moved_regrade], %i[rerun_graders rebuild_train]),
    sequence(%w[merge_train_rebuild_required], %i[rebuild_train rebuild_train], :eject_member),
    sequence(%w[provider_transient], %i[resume_session retry_step switch_provider]),
    sequence(%w[provider_usage_limit rate_limited], %i[switch_provider], :hold),
    sequence(%w[provider_auth_expired provider_auth_or_config], %i[switch_provider], :recheck_external),
    sequence(%w[provider_content_refused provider_policy_refusal], %i[switch_provider], :new_attempt),
    sequence(%w[syrus_defect], %i[deploy_fix]),
    sequence(%w[agent_max_turns provider_prompt_too_long muse_rules_context_too_large], %i[switch_provider], :retry_step),
    sequence(%w[base_branch_missing], %i[hold], :fix_config),
    sequence(%w[pr_open_no_commits_between], [], :close_no_change),
    sequence(%w[rebase_no_progress], %i[rebase], :new_attempt),
    sequence(%w[mcp_sidecar_failure], %i[retry_step retry_step]),
    sequence(%w[prepare_network_transient prepare_install_failed], %i[retry_step], :fix_config),
    sequence(%w[database_lock database_capacity github_api_transient codex_login_refresh_busy], %i[retry_step])
  ].reduce({}, :merge).freeze
end
