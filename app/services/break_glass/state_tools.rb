require "mcp"

module BreakGlass
  module StateTools
    class Refused < StandardError
      attr_reader :code

      def initialize(code)
        @code = code
        super(code.to_s)
      end
    end

    class Base < MCP::Tool
      def self.register(name, summary, id, **fields)
        tool_name name
        description summary
        @id = id
        properties = { id => { type: "integer", minimum: 1 } }.merge(fields)
        @keys = properties.keys
        input_schema(properties:, required: properties.keys.map(&:to_s), additionalProperties: false)
      end

      def self.call(server_context:, **args)
        raise Refused.new(:invalid_arguments) unless args.keys.sort == @keys.sort
        id = args.delete(@id)
        raise Refused.new(:invalid_arguments) unless id.is_a?(Integer) && id.positive?

        run = Mcp::Tools.run_from_context(server_context)
        effect = new(run, args).execute(id)
        # Keep private approval evidence and ownership details in the journal.
        after = effect.after_value.slice("state", "branch_name", "pr_number", "active_lock_key", "released_at",
          "queue_job_id", "finished_at", "preemption_reason", "locks")
        Mcp::Tools.success(effect_id: effect.id, after:)
      rescue Refused => e
        failure(e.code)
      rescue ActiveRecord::RecordNotFound
        failure(:out_of_scope)
      rescue AASM::InvalidTransition
        failure(:invalid_transition)
      rescue RepairEligibility::Ineligible
        failure(:ineligible)
      rescue ActiveRecord::RecordInvalid
        failure(:invalid_record)
      end

      def self.failure(code)
        Mcp::Tools.tool_error({ error: { code: } }.to_json)
      end

      def initialize(run, args)
        @run = run
        @args = args
        @job = run.job
      end

      def execute(id)
        ApplicationRecord.transaction(requires_new: true) do
          @subject = resolve(id)
          lineage = Lineage.lineage_records(holder)
          workflow = lineage[:workflow]
          unit = lineage[:unit]
          repair = run.workflow
          raise Refused.new(:not_authorized) unless repair
          Lineage.lock_all!([ job, repair, workflow, unit ])
          Lineage.lock_subtree!(repair, workflow)
          run.reload(lock: true)
          subject.reload(lock: true)
          authorize!(repair)
          check_scope!(workflow, unit)
          before = snapshot
          BreakGlassEffect.record!(run:, subject:, tool: self.class.tool_name, before:, inverse: before) do
            apply_and_snapshot!(before)
          end
        end
      end

      private

      attr_reader :job, :run, :subject, :args

      def holder = subject
      def snapshot = subject.slice(:state)

      def apply_and_snapshot!(_before)
        apply!
        subject.reload(lock: true)
        snapshot
      end

      # JSON's default millisecond precision loses part of database timestamps.
      def projection(record, *columns)
        record.slice(*columns).transform_values { |value| value.is_a?(Time) ? value.iso8601(6) : value }
      end

      def ownership_snapshot(unit)
        return {} unless unit

        # Both cancellation and retirement can terminalize the locked owner.
        # Its after-commit cleanup can cancel children on a different Job.
        if unit.child_work_units.where(state: WorkUnits::Ownership::ACTIVE_STATES).exists?
          raise Refused.new(:ineligible)
        end

        {
          owner: projection(unit, :id, :state, :active_dedup_key, :finished_at, :blocked_at, :blocked_until,
            :blocked_by_user_id, :blocked_reason, :blocked_details, :preemption_reason, :preempted_by_work_unit_id),
          intent: projection(unit.work_intent, :id, :state, :cancelled_at, :satisfied_at),
          owner_locks: unit.work_unit_locks.order(:id).lock.map { |lock| projection(lock, :id, :active_lock_key, :released_at) }
        }
      end

      def authorize!(repair)
        kind = Workflows::BreakGlassRepair.trigger_kind
        step = Step.lock.find_by(id: run.step_id, kind:, state: "running")
        unit = repair.work_unit
        unless run.job_id == job.id && run.running? && step&.workflow_id == repair.id &&
            repair.trigger_kind == kind && repair.job_id == job.id && repair.running? &&
            unit&.kind == kind && unit.workflow_id == repair.id && unit.running? &&
            unit.work_unit_locks.active.lock.exists?(lock_key: "job:#{job.id}") &&
            repair.artifact("break_glass_state_mutations") == true &&
            BreakGlassEffect.operator_for(run).admin?
          raise Refused.new(:not_authorized)
        end
      end

      # A representative Job cannot authorize writes on behalf of a train.
      def check_scope!(workflow, unit)
        current = Lineage.lineage_records(holder)
        raise Refused.new(:out_of_scope) unless current[:workflow] == workflow && current[:unit] == unit
        if workflow
          raise Refused.new(:out_of_scope) if workflow.job_id != job.id || workflow.id == run.workflow_id
          raise Refused.new(:out_of_scope) if workflow.runs.lock.where.not(job_id: job.id).exists?
          raise Refused.new(:out_of_scope) if Lineage.train_member_jobs([ workflow ]).any? { |id, _| id != job.id }
        end
        return unless unit

        unless unit.scope_type == "job" && unit.scope_id == job.id && unit.workflow_id == workflow&.id &&
            !unit.work_unit_members.lock.where.not(job_id: job.id).exists?
          raise Refused.new(:out_of_scope)
        end
      end
    end

    class JobTool < Base
      private

      def resolve(id)
        raise Refused.new(:out_of_scope) unless id == job.id
        job
      end
    end

    class WorkflowTool < Base
      private

      def resolve(id) = job.workflows.find(id)

      # Cancellation may lift an ordinary Workflow's outcome to its parent.
      # The Job is already locked. Record only a state change made by this call.
      def apply_and_snapshot!(before)
        return super unless before.key?("cancellation")

        prior = job.reload(lock: true).state
        after = super
        current = job.reload(lock: true).state
        if prior != current
          before["parent_state"] = prior
          after["parent_state"] = current
        end
        after
      end

      def reversible_cancellation?
        # Custom hooks can write outside the locked subtree, for example
        # updating source comments. A process kill has no database inverse.
        template = cancellation_template
        template.respond_to?(:after_cancel) && template.method(:after_cancel).owner == Workflows::Base.singleton_class &&
          subject.pending_job_closures_by_id.empty? && !subject.active_spawned_processes? &&
          !subject.job_chat_feedbacks.pending.exists?
      end

      def cancellation_template
        Workflows.for(trigger_kind: subject.trigger_kind)
      rescue ArgumentError
        nil
      end

      def cancellation_snapshot
        raise Refused.new(:ineligible) unless reversible_cancellation?

        # Base already locked the workflow subtree before the calling Run.
        projection(subject, :state, :finished_at).merge(ownership_snapshot(subject.work_unit)).merge(
          cancellation: subject.artifact("cancellation"),
          steps: subject.steps.map { |step| projection(step, :id, :state, :finished_at, :cancellation_reason, :details) },
          runs: subject.runs.map { |item| projection(item, :id, :state, :finished_at, :effective_at) },
          questions: AgentQuestion.active.where(run_id: subject.runs.select(:id)).lock.map { |q| q.slice(:id, :withdrawn_at) }
        )
      end
    end

    class RunTool < Base
      private

      def resolve(id) = job.runs.find(id)
    end

    module Transition
      def self.included(base)
        base.extend(Registration)
      end

      module Registration
        attr_reader :events

        def transition(model, events = model.aasm.events.map { |event| event.name.to_s })
          @events = events.freeze
          name = model.model_name.singular
          register("#{name}_transition", "Apply a permitted #{model.name} event on this Job.", :"#{name}_id",
            event: { type: "string", enum: events })
        end
      end

      private

      # AASM callbacks can save more than once, so saved_changes only sees
      # part of the event. Compare the two locked reads and extend the journal
      # in place before record! persists it. Keep unrelated data out of both
      # projections. Audit timestamps and revision counters must never rewind.
      def apply_and_snapshot!(before)
        original = subject.attributes.deep_dup
        after = super
        current = subject.attributes
        changed = subject.class.column_names.select do |column|
          column != "updated_at" && column != "entity_revision" && original[column] != current[column]
        end
        before.merge!(projection(original, *changed))
        after.merge!(projection(current, *changed))
      end

      def apply!(**options)
        event = args.fetch(:event)
        raise Refused.new(:unknown_event) unless self.class.events.include?(event)
        raise Refused.new(:invalid_transition) unless subject.public_send("may_#{event}?") && subject.public_send("#{event}!", **options)
        subject.save!
      end
    end

    class JobTransition < JobTool
      include Transition
      transition Job, JobStateRepair::ForceTransition::ALLOWED_EVENTS

      private

      def apply!
        event = args.fetch(:event)
        options = event == "approve" ? { via: "operator", by_user: StateTransition.current_user } : {}
        super(**options)
        expected = JobStateRepair::ForceTransition::EXPECTED_STATES.fetch(event)
        raise Refused.new(:unexpected_state) unless expected.include?(subject.reload(lock: true).state)
      end
    end

    class WorkflowTransition < WorkflowTool
      include Transition
      # Failure, success, blocking and starting work can settle other
      # intents, create locks or run hooks beyond the reversible subtree.
      CANCELLATIONS = %w[cancel dismiss].freeze
      transition Workflow, CANCELLATIONS + %w[resume_for_execution_takeover]

      private

      def snapshot
        CANCELLATIONS.include?(args[:event]) ? cancellation_snapshot : super
      end
    end

    class StepTransition < Base
      include Transition
      transition Step

      private

      def resolve(id) = Step.where(workflow_id: job.workflows.select(:id)).find(id)
    end

    class RunTransition < RunTool
      include Transition
      transition Run
    end

    class ReleaseLock < Base
      register "release_lock", "Release one lock held by terminal or stale work.", :lock_id

      private

      def resolve(id)
        units = WorkUnit.where(scope_type: "job", scope_id: job.id)
        WorkUnitLock.active.where(work_unit_id: units.select(:id)).find(id)
      end
      def holder = subject.work_unit
      def snapshot = subject.slice(:released_at, :active_lock_key)

      def apply!
        eligibility = RepairPreflight.terminal_work_unit(work_unit: holder, locked: true, stale_only: true)
        raise Refused.new(:ineligible) unless eligibility.eligible? && eligibility.affected_ids.fetch(:lock_ids).include?(subject.id)
        subject.release!
      end
    end

    class RetireWorkUnit < Base
      register "retire_work_unit", "Retire a terminal Workflow's stale WorkUnit and release its locks.", :work_unit_id

      private

      def resolve(id) = WorkUnit.where(scope_type: "job", scope_id: job.id).find(id)

      def snapshot
        ownership = ownership_snapshot(subject)
        ownership.fetch(:owner).except("id").merge(locks: ownership.fetch(:owner_locks), intent: ownership.fetch(:intent))
      end

      def apply!
        result = WorkUnits::TerminalLockCleanup.call(work_unit: subject)
        raise Refused.new(:ineligible) unless result.status == "applied"
      end
    end

    class CancelStaleWork < WorkflowTool
      register "cancel_stale_work", "Cancel one stale active Workflow and its descendants.", :workflow_id

      private

      def snapshot = cancellation_snapshot

      def apply!
        raise Refused.new(:ineligible) unless subject.may_cancel?
        WorkUnits::WorkflowCancellation.cancel!(subject, reason: WorkUnits::WorkflowCancellation::OPERATOR_STALE_WORK_REASON,
          cause: job.operator_cancellation_cause("break_glass", "run_id" => run.id))
      end
    end

    class ReenqueueWork < RunTool
      register "reenqueue_work", "Re-enqueue one queued Run of an active Workflow.", :run_id

      private

      def apply!
        raise Refused.new(:ineligible) unless subject.queued? && (subject.workflow&.queued? || subject.workflow&.running?)
        subject.reenqueue! do |dispatch, options|
          @queue_job_id = dispatch.job_id
          # Solid Queue commits independently of the primary database.
          ActiveRecord.after_all_transactions_commit do
            raise Refused.new(:enqueue_failed) unless dispatch.enqueue(options)
          end
        end
        raise Refused.new(:enqueue_failed) unless @queue_job_id
      end

      def snapshot
        super.merge(queue_job_id: @queue_job_id)
      end
    end

    class SetColumn < JobTool
      COLUMNS = {
        "branch_name" => ->(value) { value.is_a?(String) && GitBranchName.valid?(value) },
        "pr_number" => ->(value) { value.is_a?(Integer) && value.positive? }
      }.freeze
      VALUE = { type: %w[string integer null] }.freeze
      register "set_column", "Replace one Job field only if its old value still matches. Use null to clear.",
        :job_id, column: { type: "string", enum: COLUMNS.keys }, old_value: VALUE, new_value: VALUE

      private

      def resolve(id)
        raise Refused.new(:unknown_column) unless COLUMNS.key?(args[:column])
        super
      end

      def snapshot = subject.slice(args[:column])

      def apply!
        column = args.fetch(:column)
        validate = COLUMNS.fetch(column)
        value = args.fetch(:new_value)
        raise Refused.new(:stale_value) unless subject[column].eql?(args[:old_value])
        raise Refused.new(:invalid_value) unless value.nil? || validate.call(value)
        subject.update!(column => value)
      end
    end

    TOOLS = [ JobTransition, WorkflowTransition, StepTransition, RunTransition, ReleaseLock,
      RetireWorkUnit, CancelStaleWork, ReenqueueWork, SetColumn ].freeze
  end
end
