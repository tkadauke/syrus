module WorkDefinitions
  class Base
    Scope = Data.define(:type, :id)
    RefMetadata = Data.define(
      :delivery_track,
      :source_repository,
      :source_remote_kind,
      :source_ref,
      :target_repository,
      :target_remote_kind,
      :target_ref
    ) do
      def attributes
        {
          delivery_track: delivery_track,
          source_repository: source_repository,
          source_remote_kind: source_remote_kind,
          source_ref: source_ref,
          target_repository: target_repository,
          target_remote_kind: target_remote_kind,
          target_ref: target_ref
        }
      end
    end
    LANDING_LOCK_KINDS = %w[
      auto_merge
      external_pr_merge
      merge_train
      job_bundle
      landing_validation
      merge_train_validation
      job_bundle_validation
    ].freeze

    class_attribute :kind, instance_accessor: false
    class_attribute :workflow_trigger_kind, instance_accessor: false
    class_attribute :runtime_role, instance_accessor: false
    class_attribute :scope, instance_accessor: false
    class_attribute :lock_scope, instance_accessor: false
    class_attribute :parent_kind, instance_accessor: false
    class_attribute :review_publication_step_kinds, instance_accessor: false
    class_attribute :display_label, instance_accessor: false
    # Name of the plugin that owns this definition, for definitions declared
    # by a plugin engine. Nil for core definitions. A definition whose owning
    # plugin is not currently providing it is left out of the registry, so a
    # disabled plugin's work kind disappears together with its trigger kind
    # instead of dangling as a definition pointing at an unknown trigger.
    class_attribute :plugin, instance_accessor: false
    # A unit of this kind runs no Workflow: it only holds locks for work done
    # outside the engine (an operator's emergency merge). It declares no
    # workflow trigger or template.
    class_attribute :workflowless, instance_accessor: false

    self.parent_kind = nil
    self.workflowless = false
    self.review_publication_step_kinds = []
    self.display_label = nil

    def self.inherited(subclass)
      super
      WorkDefinitions.reset_registry! if defined?(WorkDefinitions)
    end

    def kind = self.class.kind
    def workflowless? = self.class.workflowless
    def workflow_trigger_kind = self.class.workflow_trigger_kind
    def runtime_role = self.class.runtime_role
    def scope = self.class.scope
    def lock_scope = self.class.lock_scope.presence || scope
    def parent_kind = self.class.parent_kind
    def label = self.class.display_label.presence || Workflow::TriggerKind.label_for(workflow_trigger_kind)
    def review_publication_step_kinds = Array(self.class.review_publication_step_kinds).map(&:to_s)

    def workflow_template
      Workflow::TriggerKind.template_for(workflow_trigger_kind)
    end

    def review_publication_step?(step_kind)
      review_publication_step_kinds.include?(step_kind.to_s)
    end

    def scope_for(job:, artifacts: {}, **)
      case scope
      when "job"
        Scope.new(type: "job", id: job.id)
      when "epic"
        Scope.new(type: "epic", id: job.epic_id)
      when "repository"
        Scope.new(type: "repository", id: job.repository_id)
      else
        Scope.new(type: scope, id: job.id)
      end
    end

    def members_for(job:, artifacts: {}, **)
      [ job ]
    end

    def ref_metadata_for(job:, artifacts: {}, **options)
      RefMetadata.new(
        delivery_track: artifacts.to_h["delivery_track"],
        source_repository: source_repository_for(job),
        source_remote_kind: "repository",
        source_ref: source_ref_for(job, artifacts: artifacts, **options),
        target_repository: target_repository_for(job),
        target_remote_kind: "repository",
        target_ref: target_ref_for(job, artifacts: artifacts, **options)
      )
    end

    def intent_gates = [ WorkIntents::Gates::Dependency, WorkIntents::Gates::RunawayProtection ]
    def unit_gates
      [
        WorkUnits::Gates::ActiveWorkLock,
        WorkUnits::Gates::WorkGateVeto,
        WorkUnits::Gates::ProviderAvailability,
        WorkUnits::Gates::ManualPause,
        WorkUnits::Gates::AdmissionControl
      ]
    end
    def preemption_policy = WorkUnits::PreemptionPolicies::None.new
    def retry_policy = WorkUnits::RetryPolicies::Operator.new
    def blocks_ci_failure? = false
    def preempts_ci_failure? = false
    def active_repair_work? = false
    def reserves_landing_locks? = false
    def retry_workflow_attempt? = false
    def recoverable_cancelled_workflow? = false
    def suppresses_layered_auto_repair? = false
    def landing_validation_prefetch_source? = false
    def landing_validation_child? = false
    # Landing work holds its lane's landing lock, so an agentic repair inside
    # it (a merge train's landing_fix) blocks every Job queued behind the
    # lane. Rationing it under the global agent-run cap let ordinary implement
    # and review Runs hold a train's critical path for as long as they kept
    # the cap full. The cap is for Job work, which job_work_workflow_kinds
    # already defines without the landing-lock kinds.
    def agent_concurrency_exempt? = landing_lock?
    def manages_own_job_lifecycle? = infrastructure?
    def grader_fanout_changed_files_base_ref(workflow:, default_base_ref:) = default_base_ref
    def grader_fanout_changed_files_log(_workflow) = nil
    def grader_fanout_baseline_selection_reason(_workflow) = nil
    def grader_fanout_reuse_enabled?(_workflow) = true
    def enforce_required_target_health_for_unaffected_graders?(_workflow) = false
    # Whether target-health narrowing still applies on an iteration whose
    # repair changed code. Off by default: "a repair touched the tree" is a
    # conservative stand-in for "every previous pass is suspect", and it is
    # right whenever a grader's real inputs are not fully described by the
    # target graph. A definition opts in when re-validating known-green
    # graders costs more than that risk is worth -- see Steps::GraderFanout.
    def target_health_narrows_after_code_changing_repair?(_workflow) = false
    def record_grader_target_selection_inputs? = false
    def landing_lock? = kind.in?(LANDING_LOCK_KINDS)
    def requires_approval? = false
    def requires_epic_readiness? = false
    def generic_intent_start_allowed? = !landing_lock?
    def materialize_behind_active_lock? = false
    def active_work_lock_wait_reason(owner_definition:)
      owner_definition&.active_work_lock_wait_reason_for_blocked_definition(self) ||
        { key: "blocked_by_active_landing_unit" }
    end
    def active_work_lock_wait_reason_for_blocked_definition(_blocked_definition) = { key: "blocked_by_active_landing_unit" }
    def active_work_lock_wait_reason_when_blocked_by_merge_train = { key: "blocked_by_active_landing_unit" }
    # One non-terminal unit per scope and kind (work_units.active_dedup_key).
    # A definition whose units are already exclusive through their lock keys
    # can opt out to let several run in one scope.
    def scope_deduplicated? = true

    def lock_conflicts_enforced?
      return true if WorkUnits::PathOwnership::PATH_GROUPS.key?(kind)
      return true if first_class? && scope == "job"

      false
    end

    def lock_keys_for(job:, member_jobs:, artifacts: {}, **options)
      keys = member_jobs.map { |member_job| "job:#{member_job.id}" }
      keys << "epic:#{job.epic_id}" if lock_scope == "epic" && job.epic_id.present?
      keys << "repository:#{job.repository_id}" if lock_scope == "repository" && job.repository_id.present?
      if landing_lock? && !child?
        lane = options[:landing_lane] || artifacts.to_h[WorkDefinitions::LANDING_LANE_ARTIFACT]
        keys << WorkDefinitions.landing_lock_key_for(job, lane: lane)
      end
      keys.uniq
    end

    def first_class? = runtime_role == "first_class"
    def child? = runtime_role == "child"
    def infrastructure? = runtime_role == "infrastructure"
    def legacy? = runtime_role == "legacy"

    private

    def source_repository_for(job)
      job.respond_to?(:effective_pr_repository) ? job.effective_pr_repository : job.repository
    end

    def target_repository_for(job)
      job.respond_to?(:effective_target_repository) ? job.effective_target_repository : job.repository
    end

    def source_ref_for(job, artifacts: {}, **)
      artifacts.to_h["source_ref"].presence ||
        artifacts.to_h["head_ref"].presence ||
        artifacts.to_h["branch_name"].presence ||
        (job.branch_name if job.respond_to?(:branch_name))
    end

    def target_ref_for(job, artifacts: {}, **options)
      options[:base_branch].presence ||
        artifacts.to_h["target_ref"].presence ||
        artifacts.to_h["base_branch"].presence ||
        target_repository_for(job)&.default_branch
    end
  end
end
