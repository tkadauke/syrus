# Recorders for formal/ORACLE.md's `simulator` models, which
# spec/formal/simulator_conformance_spec.rb runs over every work-engine
# simulation scenario at once.
#
# A recorder watches the engine take one decision. Wherever the Ruby takes it,
# the recorder exports the records the decision reads into the model's input
# and notes what the Ruby decided. After the scenario, the spec asks the
# oracle for every exported input in one `answers` call and compares. How each
# input field is derived from records is the model's `domain:` note in
# formal/mirrors.yml.
module FormalSimulators
  Observation = Struct.new(:label, :input, :ruby, keyword_init: true)

  class Recorder
    attr_reader :observations

    # `context` is the running example, for stubbing.
    def initialize(context)
      @context = context
      @observations = []
    end

    def model = self.class::MODEL

    # Hooks the engine before the scenario runs.
    def install; end

    # Called at the start of every simulation tick, before the engine acts.
    def tick(_tick); end

    # A description of the disagreement, or nil when the answer is the
    # Ruby's decision.
    def mismatch(observation, answer)
      return if answer == observation.ruby

      "#{observation.label} #{observation.input}: Ruby #{observation.ruby}, model #{answer}"
    end
  end

  # CascadeReplay.lean: StepDispatcher#fail!, the cascade a Step's failure
  # runs (from a Run's failure, a Step's, or the reconciler's replay of a lost
  # cascade). The Ruby's decision is the first of #fail!'s branches that
  # acted.
  class CascadeReplay < Recorder
    MODEL = "cascade_replay".freeze
    REMEDIATIONS = { advance: "advance", retry_step: "retry_step" }.freeze
    # The branches of #fail!. These three always act once called.
    ACTING = { advance!: "advance", handle_loop_iteration: "loop_iteration", hard_fail_workflow!: "hard_fail" }.freeze
    # These two may decline (return false) and fall through.
    DECLINING = { retry_step_after_infrastructure_failure!: "infra_retry", handle_try_failure: "try_branch" }.freeze
    STATE = :@formal_simulator_cascade

    def self.export(dispatcher, step)
      latest = step.runs.reorder(id: :desc).first
      try_node = dispatcher.send(:try_node_for, step)
      failure_code = step.details.to_h["failure_code"].presence
      {
        "remediation" => REMEDIATIONS.fetch(Step::Kind.remediation_for(step.kind)&.action, "none"),
        "retryable" => latest&.run_failure_classification&.retryable == true,
        "runs" => step.runs.count,
        "try_branch" => !!(try_node && failure_code && Array(try_node.dig("on_failure", failure_code)).any?),
        "repeated" => Runs::RepeatedFailure.stop_in_place?(latest)
      }
    end

    def install
      observations = @observations
      # #fail! returns at once for a terminal Workflow, and its in-place retry
      # requires a failed Step: the model is about a failed Step in a live
      # Workflow, so other calls are not recorded.
      @context.allow_any_instance_of(StepDispatcher).to @context.receive(:fail!).and_wrap_original do |original|
        dispatcher = original.receiver
        step = dispatcher.instance_variable_get(:@from_step)
        next original.call unless step&.failed? && !dispatcher.instance_variable_get(:@workflow).terminal?

        cascade = { outcome: nil, depth: 0 }
        observation = Observation.new(label: "#{step.kind} Step #{step.id}", input: self.class.export(dispatcher, step))
        dispatcher.instance_variable_set(STATE, cascade)
        begin
          original.call
        ensure
          dispatcher.remove_instance_variable(STATE)
          observation.ruby = { "outcome" => cascade[:outcome] }
          observations << observation
        end
      end

      ACTING.merge(DECLINING).each do |branch, outcome|
        @context.allow_any_instance_of(StepDispatcher).to @context.receive(branch).and_wrap_original do |original, *args|
          cascade = original.receiver.instance_variable_get(STATE) if original.receiver.instance_variable_defined?(STATE)
          # Only the cascade's own first branch decides; a branch it calls in
          # turn (a try branch advancing, say) is part of that outcome.
          next original.call(*args) unless cascade && cascade[:outcome].nil? && cascade[:depth].zero?

          cascade[:depth] += 1
          result = begin
            original.call(*args)
          ensure
            cascade[:depth] -= 1
          end
          cascade[:outcome] = outcome if ACTING.key?(branch) || result
          result
        end
      end
    end
  end

  # ReopenedStepLiveness.lean: the reconciler's two checks over a queued Step
  # in a running Workflow with no active Run, `queued_step_without_run` and
  # `running_step_with_terminal_runs`. At every tick each such Step is
  # exported, and the Ruby's decision is which of the two issues a
  # diagnose-only reconciler pass reports for it.
  class ReopenedStepLiveness < Recorder
    MODEL = "reopened_step_liveness".freeze
    WITHOUT_RUN = "queued_step_without_run".freeze
    TERMINAL_RUNS = "running_step_with_terminal_runs".freeze
    GRACE = WorkEngine::Reconciler::ORPHAN_RUN_GRACE_PERIOD

    # Each tick is observed twice: now, and as the reconciler would see the
    # same records once the grace had passed (its `now:`, which both the
    # export and the diagnosis read). The simulated clock barely moves, so
    # without the second look a Step is never old enough to flag.
    def tick(tick)
      subjects = Step.queued.joins(:workflow).merge(Workflow.where(state: "running")).includes(:runs, :workflow)
                     .reject { |step| step.runs.any? { |run| run.queued? || run.running? } }
      return if subjects.empty?

      [ 0.seconds, GRACE + 1.second ].each do |shift|
        reconciler = WorkEngine::Reconciler.new(source: "formal_simulator", now: Time.current + shift)
        flagged = Hash.new { |hash, kind| hash[kind] = Set.new }
        reconciler.call.issues.each do |issue|
          flagged[issue.kind.to_s].merge(Array(issue.affected_ids[:step_ids])) if [ WITHOUT_RUN, TERMINAL_RUNS ].include?(issue.kind.to_s)
        end

        subjects.each do |step|
          exported = export(reconciler, step)
          next unless exported

          @observations << Observation.new(
            label: "tick #{tick}+#{shift.to_i}s #{step.kind} Step #{step.id}", input: exported,
            ruby: { "without_run" => flagged[WITHOUT_RUN].include?(step.id), "terminal_runs" => flagged[TERMINAL_RUNS].include?(step.id) }
          )
        end
      end
    end

    # The model's five inputs, or nil for a Step outside its hypotheses
    # (the domain note's exceptions).
    def export(reconciler, step)
      workflow = step.workflow
      runs = step.runs.to_a
      reopened_at = WorkEngine::Reconciler.reopened_awaiting_run_at(step) || WorkEngine::Reconciler.barrier_held_awaiting_run_at(step)
      latest_end = runs.filter_map(&:finished_at).max
      # Delays the model does not have: an in-place retry the auto-retry
      # ladder already owns, and the propagation grace after a Run finishes.
      return nil if runs.any? && reconciler.send(:pending_in_place_step_retry?, step)
      return nil if runs.any? && reopened_at.nil? && latest_end && !reconciler.send(:older_than?, latest_end, GRACE)

      upstream = step.depends_on_steps.presence || Array(step.previous_step)
      {
        "has_runs" => runs.any?,
        "reopened_since" => reopened_at.present?,
        "grace_elapsed" => !!(reconciler.send(:older_than?, step.created_at, GRACE) &&
          (reopened_at.nil? || reconciler.send(:older_than?, reopened_at, GRACE)) &&
          reconciler.send(:upstream_handoff_settled?, upstream)),
        # The predicates may answer nil, which the classifier reads as false.
        "handoff_ready" => !!StepDispatcher.deferred_phase_handoff_ready?(step),
        "held" => !!(workflow.work_unit&.deliberate_wait_for?(step) ||
          reconciler.send(:review_barrier_waiting_on_live_review?, step) ||
          reconciler.send(:provider_routing_holding?, step) ||
          reconciler.send(:grader_admission_holding?, workflow, step) ||
          reconciler.send(:retry_backoff_pending?, step))
      }
    end
  end

  # ApprovedProgress.lean: what names an approved Job. At every tick each
  # approved Job (an external PR has no rebase of Syrus's) is exported with its
  # own and its repository's other active rebase units, and the Ruby's
  # decision is the reason LandingQueueProcessor#blockage_for gives: whether
  # there is one, and whether it is the rebase-slot wait.
  class ApprovedProgress < Recorder
    MODEL = "approved_progress".freeze
    SLOT_WAIT = LandingQueueProcessor::REBASE_SLOT_WAIT_KEY
    OWN_REBASE = "active_workflow".freeze

    def tick(tick)
      processor = LandingQueueProcessor.new
      Job.where(state: "approved").includes(:repository).find_each do |job|
        next if job.external_pr?

        units = WorkUnit.where(kind: RebaseWorkflowSelector::TRIGGER_KINDS, repository_id: job.repository_id,
          state: WorkUnits::Ownership::ACTIVE_STATES).where.not(workflow_id: nil).includes(:workflow).to_a
        own, others = units.partition { |unit| unit.workflow.job_id == job.id }
        key = processor.send(:blockage_for, job)[:blocked_reason]&.then { |reason| reason[:key] || reason["key"] }&.to_s
        # One own rebase at a time; a runnable one is the one that moves.
        own_state = own.map(&:state).min_by { |state| WorkUnits::Ownership::RUNNABLE_STATES.include?(state) ? 0 : 1 }

        @observations << Observation.new(
          label: "tick #{tick} Job #{job.id}",
          input: {
            "blocker" => key.present? && key != SLOT_WAIT && !(key == OWN_REBASE && own_state),
            "needs_rebase" => LandingQueueProcessor::REBASE_REQUIRED_MERGEABLE_STATES.include?(job.github_mergeable_state.to_s),
            "own" => own_state,
            "others" => others.map(&:state)
          },
          ruby: { "named" => key.present?, "slot_wait" => key == SLOT_WAIT }
        )
      end
    end
  end

  # BranchBound.lean: StepDispatcher#try_node_for, which Try a Step's failure
  # expands. Every call is observed. A Try's depth is its place among the
  # template's Trys of the Step's kind in #workflow_template_nodes order,
  # which visits a Try before the Trys its branches nest.
  class BranchBound < Recorder
    MODEL = "branch_bound".freeze

    def install
      observations = @observations
      @context.allow_any_instance_of(StepDispatcher).to @context.receive(:try_node_for).and_wrap_original do |original, step|
        dispatcher = original.receiver
        node = original.call(step)
        trys = dispatcher.send(:workflow_template_nodes).select { |n| n["type"] == "try" && n["step"].to_s == step.kind }
        details = step.details.to_h
        try_id = details["try_id"].presence
        observations << Observation.new(
          label: "#{step.kind} Step #{step.id}",
          input: {
            "try_depth" => try_id && trys.index { |n| n["id"] == try_id },
            "matches_any_try" => try_id.nil? && !details[StepDispatcher::BRANCH_PLAIN_STEP],
            "k" => trys.size
          },
          ruby: { "expands" => node && trys.index(node) }
        )
        node
      end
    end
  end

  # LockOrder.lean: Syrus::LockOrder::Checker, the row-lock order. Every lock
  # the checker sees (a locking query, or a row write: specs count writes as
  # locks) is exported per transaction, in the order taken, with each row's
  # "the transaction inserted it" flag as the checker reads it. NOWAIT
  # requests, which the checker never sees, are tapped from the locking query
  # so the model's NOWAIT rule is compared too. The Ruby's decision is, per
  # request, whether the checker reported an inversion. An inversion both
  # sides agree on is reported as well: the model proves the hierarchy free of
  # lock cycles, so a lock site that runs against it fails here even where the
  # engine rescued the checker's error.
  class LockOrder < Recorder
    MODEL = "lock_order".freeze
    # The Lean model's nine. A model Syrus::LockOrder ranks outside them is
    # exported too, and the oracle refuses it.
    MODELS = %w[ AppSetting User Epic Job WorkIntent WorkUnit Workflow Step Run ].freeze
    CHECKER = ::Syrus::LockOrder::Checker

    class << self
      attr_accessor :active
    end

    # The checker drops a NOWAIT request before it observes anything; this
    # sees it, while a recorder is active.
    module NowaitTap
      private

      def exec_queries(...)
        records = super
        recorder = LockOrder.active
        recorder.nowait(klass, records.map(&:id)) if recorder && lock_value.is_a?(String) && lock_value.include?("NOWAIT")
        records
      end
    end

    def install
      ActiveRecord::Relation.prepend(NowaitTap) unless ActiveRecord::Relation.ancestors.include?(NowaitTap)
      LockOrder.active = self
      @transactions = {}.compare_by_identity
      recorder = self
      reported = nil
      # Reports are noted instead of raised, as bin/simulator's :record mode
      # does, so the engine runs on and every later request is compared.
      @context.allow(CHECKER).to @context.receive(:report).and_wrap_original do |_original, violation|
        reported << violation if reported
        nil
      end
      @context.allow(CHECKER).to @context.receive(:observe).and_wrap_original do |original, model_class, connection, ids: []|
        request = recorder.request(model_class, connection, ids)
        next original.call(model_class, connection, ids:) unless request

        reported = []
        begin
          original.call(model_class, connection, ids:)
        ensure
          request[:ruby] = reported.any?
          reported = nil
        end
      end
    end

    # A new request, recorded in its transaction, or nil outside the model:
    # an unranked model, or no application transaction (a lock taken outside
    # one ends with its statement).
    def request(model_class, connection, ids)
      name = model_class.base_class.name
      return unless MODELS.include?(name) || ::Syrus::LockOrder.rank_for(model_class)

      root = CHECKER.send(:application_transaction, connection)
      return unless root

      rows = ids.map { |id| { "id" => Integer(id), "created" => !!CHECKER.send(:created_in?, connection, root, [ name, id ]) } }
      record(root, { "model" => name, "rows" => rows, "nowait" => false, ruby: false })
    end

    def nowait(model_class, ids)
      name = model_class.base_class.name
      root = CHECKER.send(:application_transaction, model_class.connection)
      return unless root && MODELS.include?(name)

      record(root, { "model" => name, "rows" => ids.map { |id| { "id" => Integer(id), "created" => false } }, "nowait" => true, ruby: false })
    end

    # One observation per transaction that took two or more locks: a single
    # lock cannot run against an order.
    def observations
      @built ||= begin
        LockOrder.active = nil if LockOrder.active.equal?(self)
        @transactions.values.select { |locks| locks.size > 1 }.map do |locks|
          Observation.new(
            label: locks.map { |lock| lock["model"] }.join(" > "),
            input: { "locks" => locks.map { |lock| lock.except(:ruby) } },
            ruby: { "inverts" => locks.map { |lock| lock[:ruby] } }
          )
        end
      end
    end

    def mismatch(observation, answer)
      disagreement = super
      return disagreement if disagreement
      return unless answer["inverts"].any?

      "#{observation.label} #{observation.input}: runs against the hierarchy (both sides report #{answer['inverts']})"
    end

    private

    def record(root, request)
      (@transactions[root] ||= []) << request
      request
    end
  end

  RECORDERS = [ CascadeReplay, ReopenedStepLiveness, ApprovedProgress, BranchBound, LockOrder ].freeze

  # An optional `->(scenario, recorders)` hook, to inspect what each scenario
  # reached while widening the scenarios.
  class << self
    attr_accessor :coverage
  end
end
