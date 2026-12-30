module WorkUnits
  class Launcher
    class LockConflict < StandardError
      attr_reader :lock_key, :work_unit

      def initialize(lock_key:, work_unit:)
        work_unit ||= PendingWorkUnit.new
        @lock_key = lock_key
        @work_unit = work_unit
        label = work_unit.respond_to?(:label) ? work_unit.label : "active WorkUnit ##{work_unit.id}"
        super("#{label} already owns lock #{lock_key}")
      end
    end

    # Stands in for a lock owner the launcher could not identify. LockConflict
    # consumers read the owner's kind and id, so it answers both (nil) rather
    # than turning a harmless deferral into a NoMethodError.
    PendingWorkUnit = Data.define(:id, :slug) do
      def initialize(id: nil, slug: "unknown active WorkUnit")
        super
      end

      def kind = nil

      def label
        slug
      end
    end

    ACTIVE_DEDUP_OWNER_LOOKUP_ATTEMPTS = 3
    ACTIVE_DEDUP_OWNER_LOOKUP_DELAY = 0.05

    Result = Data.define(:workflow, :run, :intent, :work_unit, :status, :reason, :gate_result) do
      def started? = status == "started"
      def blocked? = status == "blocked"
      def not_started? = status == "not_started"
    end

    def self.instantiate(kind:, job:, artifacts: nil, agent_provider: nil, idempotency_key: nil, source_type: "workflow_launch", source_id: nil, **options)
      new(
        kind: kind,
        job: job,
        artifacts: artifacts,
        agent_provider: agent_provider,
        idempotency_key: idempotency_key,
        source_type: source_type,
        source_id: source_id,
        options: options
      ).instantiate
    end

    # A unit of a workflow-less definition (an emergency merge, NY43): it runs
    # no Workflow, so it is started here, through WorkUnit#mark_running!,
    # which acquires its lock keys first, and finished by the caller. Raises
    # LockConflict when an active unit already owns one of its locks.
    def self.start_workflowless!(kind:, job:, source_type: "workflowless_launch", source_id: nil)
      new(kind: kind, job: job, artifacts: nil, agent_provider: nil, idempotency_key: nil,
        source_type: source_type, source_id: source_id, options: {}).start_workflowless!
    end

    def self.instantiate_intent!(intent, artifacts: nil, agent_provider: nil, **options)
      relaunch_context = relaunch_context_for_intent!(intent)
      artifacts = relaunch_artifacts_for(intent, artifacts)
      new(
        kind: intent.kind,
        job: relaunch_context.job,
        artifacts: artifacts,
        agent_provider: agent_provider,
        idempotency_key: intent.idempotency_key,
        source_type: intent.source_type.presence || "work_intent_relaunch",
        source_id: intent.source_id,
        options: options.merge(member_jobs: relaunch_context.member_jobs),
        existing_intent: intent
      ).instantiate
    end

    def self.create_and_start!(
      kind:, job:, artifacts: nil, agent_provider: nil, idempotency_key: nil,
      source_type: "workflow_launch", source_id: nil, before_start: nil,
      completion_aware: false, **options
    )
      workflow = instantiate(
        kind: kind,
        job: job,
        artifacts: artifacts,
        agent_provider: agent_provider,
        idempotency_key: idempotency_key,
        source_type: source_type,
        source_id: source_id,
        completion_aware: completion_aware,
        **options
      )
      if completion_aware && workflow.succeeded?
        unit = workflow.work_unit
        return Result.new(
          workflow: workflow,
          run: nil,
          intent: unit&.work_intent,
          work_unit: unit,
          status: "not_started",
          reason: "already_succeeded",
          gate_result: nil
        )
      end

      before_start&.call(workflow)
      start!(workflow)
    end

    def self.not_started_result(workflow, unit)
      Result.new(
        workflow: workflow,
        run: nil,
        intent: unit&.work_intent,
        work_unit: unit,
        status: "not_started",
        reason: not_started_reason_for(workflow.reload),
        gate_result: nil
      )
    end
    private_class_method :not_started_result

    def self.start!(workflow, **options)
      unit = workflow.work_unit
      ensure_landing_job_state!(workflow, unit)
      # Already started, or still waiting its recorded turn behind an Epic
      # sibling: start_workflow would return without a Run or any other
      # effect. Skip the provider routing and WorkUnit gates in front of it.
      # Filing and starting an Epic offers every child Workflow a start many
      # times over, and paying routing for each offer made confirming a
      # five-Job Epic take half a minute.
      unless StepDispatcher.startable_first_step(workflow) && !StepDispatcher.sibling_turn_wait_recorded?(workflow)
        return not_started_result(workflow, unit)
      end

      StepDispatcher.refresh_default_workflow_agent_provider!(workflow)
      if unit
        gate_result = Scheduler.evaluate!(unit)
        if gate_result.blocked?
          schedule_blocked_recheck!(workflow, gate_result)
          return Result.new(
            workflow: workflow,
            run: nil,
            intent: unit.work_intent,
            work_unit: unit,
            status: "blocked",
            reason: gate_result.reason,
            gate_result: gate_result
          )
        end
      end

      run = StepDispatcher.start_workflow(workflow, **options)
      Result.new(
        workflow: workflow,
        run: run,
        intent: unit&.work_intent,
        work_unit: unit,
        status: run ? "started" : "not_started",
        reason: run ? nil : not_started_reason_for(workflow.reload),
        gate_result: nil
      )
    end

    def self.not_started_reason_for(workflow)
      return StepDispatcher::PROVIDER_ROUTING_HOLD_REASON if StepDispatcher.provider_routing_held?(workflow)

      start_block = WorkUnits::StartBlock.for(workflow)
      start_block.data[:reason] ||
        start_block.reason ||
        workflow.artifact("start_cancelled_reason").presence
    end

    def self.schedule_blocked_recheck!(workflow, gate_result)
      return if gate_result.reason == WorkUnits::Gates::ManualPause::REASON

      wait_until = gate_result.retry_at
      priority = workflow.solid_queue_priority
      if wait_until&.future?
        WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait_until: wait_until, priority: priority)
      else
        WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: StepDispatcher::START_BLOCKED_BACKOFF, priority: priority)
      end

      return unless workflow.landing_workflow?

      LandingQueueProcessorJob.set(wait: landing_recheck_delay(wait_until), priority: priority).perform_later
    end

    def self.landing_recheck_delay(wait_until)
      return StepDispatcher::START_BLOCKED_BACKOFF unless wait_until&.future?

      [ wait_until - Time.current, StepDispatcher::START_BLOCKED_BACKOFF.to_i ].max.seconds
    end

    def self.ensure_landing_job_state!(workflow, unit)
      return unless workflow.landing_workflow?
      return unless unit&.definition&.first_class?
      return unless unit.definition.scope == "job"

      LandingWorkJobState.ensure_landing!(
        job: workflow.job,
        workflow: workflow,
        reason: "landing_work_start"
      )
    end

    RelaunchContext = Data.define(:job, :member_jobs)

    def self.relaunch_context_for_intent!(intent)
      previous_unit = intent.work_units.includes(:workflow, work_unit_members: :job).order(created_at: :desc, id: :desc).first
      previous_workflow = previous_unit&.workflow
      snapshot_members = previous_unit&.work_unit_members&.sort_by(&:id)&.map(&:job)&.compact || []

      job = previous_workflow&.job || representative_job_for_intent(intent, snapshot_members)
      unless job
        raise ArgumentError, "cannot instantiate WorkIntent ##{intent.id}: no representative job for #{intent.scope_type.inspect} scope"
      end

      RelaunchContext.new(job: job, member_jobs: snapshot_members.presence)
    end

    def self.relaunch_artifacts_for(intent, artifacts)
      return artifacts if artifacts

      intent.payload_artifacts.presence || {}
    end

    def self.representative_job_for_intent(intent, snapshot_members)
      WorkIntentScope.for(intent.scope_type).representative_job(
        scope_id: intent.scope_id,
        repository_id: intent.repository_id,
        snapshot_members: snapshot_members
      )
    end

    def initialize(kind:, job:, artifacts:, agent_provider:, idempotency_key:, source_type:, source_id:, options:, existing_intent: nil)
      @definition = WorkDefinitions.for(kind)
      @job = job
      @pending_feedback = recovery_feedback
      @artifacts = artifacts.to_h.merge(feedback_artifacts)
      @agent_provider = agent_provider
      @idempotency_key = idempotency_key
      @source_type = source_type
      @source_id = source_id
      @options = options
      @planned_execution_override = @options.delete(:planned_execution_requirements)
      @member_jobs_override = Array(@options.delete(:member_jobs)).presence
      @parent_work_unit = @options.delete(:parent_work_unit)
      @completion_aware = @options.delete(:completion_aware)
      @existing_intent = existing_intent
      @scope = @definition.scope_for(job: job, artifacts: payload_artifacts, **options)
      @member_jobs = @member_jobs_override || @definition.members_for(job: job, artifacts: payload_artifacts, **options)
      @ref_metadata = @definition.ref_metadata_for(job: job, artifacts: payload_artifacts, **options)
    end

    def start_workflowless!
      raise ArgumentError, "#{definition.kind} runs a Workflow; use instantiate" unless definition.workflowless?

      # Same savepoint as #instantiate: a LockConflict must not leave an
      # orphaned requested WorkIntent behind in a caller's transaction.
      WorkIntent.transaction(requires_new: true) do
        intent = find_or_create_intent!
        unit = create_unit!(intent)
        create_locks!(unit)
        create_members!(unit)
        unit.mark_running!
        unit
      end
    end

    # The savepoint (requires_new) makes a rejected launch leave nothing
    # behind. Callers such as Job#create_initial_run_unless_started rescue
    # LockConflict inside an enclosing transaction; without a savepoint the
    # WorkIntent row created before the conflict was detected survived that
    # rescue and committed as a requested intent with no WorkUnit. JobWakeup
    # later started that orphan as soon as the job went idle, running a whole
    # second implementation of an already implemented job.
    def instantiate
      # Establish the remote branch before materializing the durable need for
      # it. Once the Workflow/WorkUnit exists, deletion safety sees that work;
      # doing this later in #start! can invert Job against launcher-held locks.
      # A caller may already own an outer transaction, so acquire the Job's
      # Epic lineage before the fence's Job lock; the savepoint below cannot
      # release either lock independently from that outer transaction.
      Lineage.lock_all!([ job ])
      BranchCleanup::DeletionFence.ensure_present!(job: job)

      WorkIntent.transaction(requires_new: true) do
        job.ensure_planned_execution_requirements!
        JobExecutionOwnership.apply_pending_claim!(job: job)
        intent = find_or_create_intent!
        intent.lock! if idempotency_key.present?
        if (workflow = active_workflow_for(intent))
          return workflow
        end
        if (workflow = succeeded_workflow_for(intent))
          return workflow
        end

        unit = create_unit!(intent)
        create_locks!(unit)
        workflow = definition.workflow_template.instantiate(**instantiate_arguments)
        feedback_ids = Array(workflow.artifact("job_chat_feedback_ids"))
        job.job_chat_feedbacks.pending.where(id: feedback_ids).update_all(workflow_id: workflow.id, updated_at: Time.current) if feedback_ids.any?
        unit.update!(workflow: workflow)
        create_members!(unit)
        preempt_superseded_ci_repairs!(unit) if definition.preempts_ci_failure?
        workflow
      end
    end

    private

    attr_reader :definition, :job, :agent_provider, :idempotency_key, :source_type, :source_id, :options, :ref_metadata, :existing_intent, :parent_work_unit

    def recovery_feedback
      return JobChatFeedback.none unless definition.retry_workflow_attempt?

      job.job_chat_feedbacks.pending.oldest_first
    end

    def feedback_artifacts
      records = @pending_feedback.to_a
      return {} if records.empty?

      {
        "chat_feedback" => records.map(&:feedback).join("\n\n"),
        "job_chat_feedback_ids" => records.map(&:id)
      }
    end

    def find_or_create_intent!
      if existing_intent
        persist_payload_artifacts!(existing_intent)
        return existing_intent
      end
      return WorkIntent.create!(intent_attributes) if idempotency_key.blank?

      WorkIntent.find_or_create_by!(idempotency_key: idempotency_key) do |intent|
        intent.assign_attributes(intent_attributes)
      end.tap { |intent| persist_payload_artifacts!(intent) }
    end

    def persist_payload_artifacts!(intent)
      artifacts = payload_artifacts
      return if artifacts.blank?
      return if intent.payload_artifacts == artifacts

      intent.update!(payload_artifacts: artifacts)
    end

    def intent_attributes
      {
        kind: definition.kind,
        state: "requested",
        repository: job.repository,
        scope_type: scope_type,
        scope_id: scope_id,
        priority: job.priority,
        actor: (job.owner_user_id.nil? || job.owner_user_id == job.user_id) ? job.user : job.owner_user,
        source_type: source_type,
        source_id: source_id,
        payload_artifacts: payload_artifacts
      }.merge(ref_metadata.attributes)
    end

    def active_workflow_for(intent)
      return nil if idempotency_key.blank?

      unit = intent.work_units
        .where(state: %w[queued blocked running])
        .where.not(workflow_id: nil)
        .includes(:workflow)
        .order(created_at: :desc, id: :desc)
        .first
      unit&.workflow
    end

    def succeeded_workflow_for(intent)
      return nil unless @completion_aware && idempotency_key.present?

      unit = intent.work_units
        .joins(:workflow)
        .where(work_units: { state: "succeeded" })
        .where(workflows: { state: "succeeded" })
        .includes(:workflow)
        .order("work_units.created_at DESC, work_units.id DESC")
        .first
      unit&.workflow
    end

    def create_unit!(intent)
      WorkUnit.create!(
        work_intent: intent,
        kind: definition.kind,
        state: "queued",
        repository: job.repository,
        scope_type: scope_type,
        scope_id: scope_id,
        parent_work_unit: parent_work_unit,
        **unit_ref_metadata_attributes(intent)
      )
    rescue ActiveRecord::RecordNotUnique
      # The adapter does not say which unique index was violated, so ask the
      # data: if an active unit now owns this dedup key, the lost race is the
      # one handled here; otherwise it is some other violation.
      dedup_key = "#{scope_type}:#{scope_id}:#{definition.kind}"
      owner = active_dedup_owner_for_conflict(dedup_key)
      raise unless owner

      raise LockConflict.new(lock_key: dedup_key, work_unit: owner)
    end

    def unit_ref_metadata_attributes(intent)
      return ref_metadata.attributes unless existing_intent

      ref_metadata.attributes.merge(
        delivery_track: intent.delivery_track,
        source_repository: intent.source_repository,
        source_remote_kind: intent.source_remote_kind,
        source_ref: intent.source_ref,
        target_repository: intent.target_repository,
        target_remote_kind: intent.target_remote_kind,
        target_ref: intent.target_ref
      )
    end

    def create_members!(unit)
      member_jobs.each_with_index do |member_job, index|
        unit.work_unit_members.create!(
          job: member_job,
          role: index.zero? ? "primary" : "member"
        )
      end
    end

    def create_locks!(unit)
      definition.lock_keys_for(job: job, member_jobs: member_jobs, artifacts: payload_artifacts, **options).each do |lock_key|
        create_lock!(unit, lock_key)
      end
    end

    # "epic_feedback:<epic_id>" is a deliberate cross-job serialization
    # queue (SerializesEpicFeedback): a sibling job's feedback workflow is
    # meant to materialize now, sit blocked, and run for real once its
    # turn comes. Every other lock key represents "is this
    # same job/scope already doing conflicting work" — for those, letting
    # a second WorkUnit materialize and later run unattended is the
    # duplicate-workflow bug , so it must be rejected outright.
    ADVISORY_LOCK_KEY_PREFIX = "epic_feedback:".freeze

    def create_lock!(unit, lock_key, retried: false)
      if (owner = Ownership.active_unit_for_lock_key(lock_key))
        return if Ownership.nonblocking_main_branch_repair_repository_lock?(owner, lock_key)
        return if materialize_behind_active_lock?
        raise LockConflict.new(lock_key: lock_key, work_unit: owner) if enforce_lock_conflict?(lock_key)

        return
      end

      unit.work_unit_locks.create!(lock_key: lock_key)
    rescue ActiveRecord::RecordNotUnique
      owner = Ownership.active_unit_for_lock_key(lock_key)
      # The holder released the key between our insert and the lookup: try
      # once more, then fail closed instead of returning without a lock.
      if owner.nil?
        raise LockConflict.new(lock_key: lock_key, work_unit: nil) if retried

        return create_lock!(unit, lock_key, retried: true)
      end
      return if materialize_behind_active_lock?

      if owner &&
          enforce_lock_conflict?(lock_key) &&
          !Ownership.nonblocking_main_branch_repair_repository_lock?(owner, lock_key)
        raise LockConflict.new(lock_key: lock_key, work_unit: owner)
      end
    end

    def enforce_lock_conflict?(lock_key)
      return false unless definition.lock_conflicts_enforced?

      !lock_key.to_s.start_with?(ADVISORY_LOCK_KEY_PREFIX)
    end

    def materialize_behind_active_lock?
      definition.materialize_behind_active_lock?
    end

    def preempt_superseded_ci_repairs!(unit)
      member_jobs.each do |member_job|
        active_ci_repair_units_for(member_job, excluding: unit).each do |ci_unit|
          next unless ci_unit.workflow

          WorkUnits::WorkflowCancellation.cancel!(
            ci_unit.workflow,
            reason: "superseded_by_rebase",
            cause: { kind: "stack_topology_repair", initiator_class: "WorkUnit", initiator_id: unit.id,
                     control_path: "launcher#preempt_superseded_ci_repairs!",
                     source: { "work_unit_id" => unit.id, "replacement_workflow_id" => unit.workflow_id,
                               "workflow_id" => ci_unit.workflow.id } },
            artifacts: {
              "cancelled_reason" => Workflow::SUPERSEDED_BY_REBASE_REASON,
              "preempted_by_work_unit_id" => unit.id,
              "preempted_by_workflow_id" => unit.workflow_id,
              "preemption_reason" => "superseded_by_rebase"
            },
            by_work_unit: unit
          )
        end
      end
    end

    def active_ci_repair_units_for(member_job, excluding:)
      WorkUnit
        .joins(:work_unit_members)
        .where(work_unit_members: { job_id: member_job.id })
        .where(kind: "ci_failure", state: %w[queued blocked running])
        .where.not(id: excluding.id)
        .includes(:workflow)
    end

    def active_dedup_owner_for_conflict(dedup_key)
      ACTIVE_DEDUP_OWNER_LOOKUP_ATTEMPTS.times do |index|
        ActiveRecord::Base.connection.clear_query_cache
        owner = ActiveRecord::Base.uncached { Ownership.active_unit_for_dedup_key(dedup_key) }
        return owner if owner

        sleep(ACTIVE_DEDUP_OWNER_LOOKUP_DELAY) if index < ACTIVE_DEDUP_OWNER_LOOKUP_ATTEMPTS - 1
      end

      nil
    end

    def scope_type
      scope.type
    end

    def scope_id
      scope.id
    end

    def member_jobs
      @member_jobs
    end

    def payload_artifacts
      @artifacts || {}
    end

    def raw_artifacts
      @artifacts
    end

    def instantiate_arguments
      {
        job: job,
        artifacts: raw_artifacts,
        agent_provider: agent_provider,
        planned_execution_requirements: planned_execution_requirements
      }.merge(options)
    end

    def scope
      @scope
    end

    def planned_execution_requirements
      @planned_execution_requirements ||= PlannedExecutionRequirement.for_workflow(
        job: job,
        override: @planned_execution_override
      )
    end
  end
end
