class Step
  module Kind
    # Failure policy symbols used by StepDispatcher#fail!:
    #   :advance        — step advances past failure (grader: siblings still run)
    #   :loop_iteration — drives the retry_until loop counter (grader_collect, grade)
    #   :default        — workflow fails unless a try-branch handles it
    #
    # These are the step-kind half of the remediation vocabulary; see
    # Step::Kind.remediation_for, which states each one as a Remediation action
    # so the in-flight and reconciliation planes name the same outcomes.
    #
    # reconcile_strategy maps to a RunCompletionReconciler method suffix:
    #   nil           — not reconcilable (most steps)
    #   :pr_open      → reconcile_pr_open
    #   :auto_merge   → reconcile_auto_merge
    #   :external_pr_merge → reconcile_external_pr_merge
    #   :merge_train_land → reconcile_merge_train_land
    #
    # skip_if_artifact: artifact key whose presence causes StepDispatcher to
    #   skip-and-succeed this queued step without running it.
    #
    # triggers_auto_approval: true for the terminal grader step kinds that
    #   fire AutoApprovalRule after a successful grade.
    #
    # advance_handler: optional class called by StepDispatcher after this
    #   step succeeds, before the default linear successor is enqueued.
    #
    # required_mcp_tools: MCP tools the agent MUST call during this step.
    #
    # dynamic_required_mcp_tools: optional callable for step kinds whose
    # required tools come from provider contracts at run time.
    #
    # runtime_inserted: true for a step kind the template never describes --
    #   Steps::GraderFanout materializes one `grader` Step per configured
    #   grader at run time. Template matching has to drop these before
    #   comparing, and StepDispatcher used to do that by naming "grader"
    #   directly.
    #
    # review_gate: for a reviewer step that ends a loop by verdict. Declares the
    #   artifact its verdicts land in, which verdicts exit the loop, and the
    #   cancellation reason recorded when they do. StepDispatcher used to carry
    #   one hardcoded copy of this per reviewer, so a third reviewer cost a
    #   third copy; it now reads whatever the step kind declares.
    #
    # agent_role: AgentRole constant this step's agent runs as, for steps whose
    #   role is not the default implementer. Both core and plugin-owned
    #   agentic steps declare specialized roles here.
    #
    # required_toolchain: worker class retained when retry changes the workflow trigger.
    #
    # worker_checks: worker environment smoke checks this step needs beyond
    #   the ones every Run needs, as `{ name:, command: [...] }` hashes. Each
    #   command runs at worker boot (WorkerEnvironmentSmoke); a worker whose
    #   check failed is not chosen for this step kind. A plugin whose step
    #   shells out to its own tool declares it here so a worker missing the
    #   tool stops claiming the step instead of failing it.
    #
    # worker_checks_resolver: optional class name (String) responding to
    #   `call(workflow:, step:)` and returning the subset of the declared
    #   `worker_checks` names this particular step needs, so a step that will
    #   skip without touching its tool is not held on that tool's check.
    #   Fail closed: a resolver that raises or returns a non-array leaves every
    #   declared check required.
    Entry = Data.define(:kind, :handler, :label, :style, :agentic,
                        :required_mcp_tools, :dynamic_required_mcp_tools,
                        :fail_policy, :reconcile_strategy,
                        :skip_if_artifact, :triggers_auto_approval, :repair_semantics,
                        :advance_handler, :agent_role,
                        :resource_profile_step_kinds, :resource_profile_grader_name_key,
                        :resource_profile_fallback_step_kinds, :resource_profile_default_overrides, :waits_for_terminal_step_kind,
                        :review_gate, :panel_capable, :reviewer_target_required, :runtime_inserted,
                        :outcome_override_collector_kind, :placement_policy, :worker_checks,
                        :worker_checks_resolver, :required_toolchain) do
      def initialize(kind:, handler:, label:, style:, agentic:,
                     required_mcp_tools: [],
                     dynamic_required_mcp_tools: nil,
                     fail_policy: :default,
                     reconcile_strategy: nil,
                     skip_if_artifact: nil,
                     triggers_auto_approval: false,
                     repair_semantics: nil,
                     advance_handler: nil,
                     agent_role: nil,
                     resource_profile_step_kinds: nil,
                     resource_profile_grader_name_key: nil,
                     resource_profile_fallback_step_kinds: nil,
                     resource_profile_default_overrides: nil,
                     waits_for_terminal_step_kind: nil,
                     review_gate: nil,
                     panel_capable: false,
                     reviewer_target_required: false,
                     runtime_inserted: false,
                     outcome_override_collector_kind: nil,
                     placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE,
                     worker_checks: [],
                     worker_checks_resolver: nil, required_toolchain: nil)
        repair_semantics ||= agentic ? :agentic : :operator_review
        worker_checks = Array(worker_checks).map { |check| check.to_h.transform_keys(&:to_s).freeze }.freeze
        resource_profile_step_kinds ||= [ kind ]
        resource_profile_fallback_step_kinds ||= []
        super
      end

      def required_mcp_tools_for(job:, workflow:, run:)
        dynamic_tools =
          if dynamic_required_mcp_tools
            Array(dynamic_required_mcp_tools.call(job: job, workflow: workflow, run: run))
          else
            []
          end

        (Array(required_mcp_tools) + dynamic_tools).map(&:to_s).reject(&:blank?).uniq
      end

      # Same rule as Workflow::TriggerKind#template_class: a handler containing
      # "::" belongs to whichever plugin owns the step and is already qualified.
      def handler_class
        handler.to_s.include?("::") ? handler.to_s.constantize : "Steps::#{handler}".constantize
      end

      def advance_handler_class
        advance_handler&.constantize
      end

      def deterministic_idempotent_repair?
        repair_semantics == :deterministic_idempotent
      end

      def publication_repair?
        repair_semantics == :publication
      end

      def rebuild_repair?
        repair_semantics == :rebuild
      end

      def resource_profile_keys_for(step = nil)
        resource_profile_step_kinds.map do |profile_step_kind|
          grader_name =
            if profile_step_kind == kind && resource_profile_grader_name_key.present?
              step&.details.to_h[resource_profile_grader_name_key].to_s
            elsif profile_step_kind == kind
              ""
            else
              nil
            end
          [ profile_step_kind, grader_name ]
        end
      end

      def resource_profile_lookup_groups_for(step = nil)
        [
          resource_profile_keys_for(step),
          resource_profile_fallback_step_kinds.map { |profile_step_kind| [ profile_step_kind, nil ] }
        ].reject(&:empty?)
      end

      def resource_profile_defaults
        return nil if resource_profile_default_overrides.blank?

        WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS.merge(resource_profile_default_overrides)
      end

      def placement_policy_for(repository)
        return Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE unless Feature.distributed_workflow_dag_enabled?(repository)

        placement_policy
      end
    end

    BUILT_IN_ENTRIES = [
      Entry.new(kind: "prepare",            handler: "Prepare",            label: "Prepare workspace",         style: "bg-gray-100 text-gray-700",   agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "implement",          handler: "Implement",          label: "Implement",                  style: "bg-blue-100 text-blue-700",   agentic: true),
      Entry.new(kind: "format",             handler: "Format",             label: "Format",                     style: "bg-lime-100 text-lime-700",   agentic: false,
                fail_policy: :advance,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "generate",           handler: "Generate",           label: "Generate",                   style: "bg-lime-200 text-lime-800",   agentic: false,
                fail_policy: :advance,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "run_skill",          handler: "RunSkill",           label: "Run skill",                  style: "bg-lime-100 text-lime-700",   agentic: true),
      Entry.new(kind: "investigate",        handler: "Investigate",        label: "Investigate",                style: "bg-cyan-100 text-cyan-700",   agentic: true),
      Entry.new(kind: "unland_revert",      handler: "UnlandRevert",       label: "Reverse landed commits",      style: "bg-orange-100 text-orange-800", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "unland_conflict",    handler: "UnlandConflict",     label: "Resolve rollback conflicts",  style: "bg-orange-200 text-orange-900", agentic: true),
      Entry.new(kind: "submit_report",      handler: "SubmitReport",       label: "Submit report",              style: "bg-cyan-200 text-cyan-800",   agentic: true,
                agent_role: AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
                required_mcp_tools: %w[submit_report],
                skip_if_artifact: "investigation_report"),
      Entry.new(kind: "adversarial_review", handler: "AdversarialReview",  label: "Adversarial review",        style: "bg-rose-100 text-rose-700",   agentic: true,
                agent_role: AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER,
                panel_capable: true,
                required_mcp_tools: %w[submit_adversarial_review],
                resource_profile_fallback_step_kinds: %w[implement],
                review_gate: {
                  artifact_key: "adversarial_review_iterations",
                  exit_verdicts: %w[approved skipped],
                  cancellation_reason: "adversarial_review_approved"
                }),
      Entry.new(kind: "security_review",    handler: "SecurityReview",     label: "Security review",           style: "bg-orange-100 text-orange-700", agentic: true,
                agent_role: AgentRole::WORKFLOW_SECURITY_REVIEWER,
                panel_capable: true,
                required_mcp_tools: %w[submit_security_review],
                resource_profile_fallback_step_kinds: %w[implement],
                review_gate: {
                  artifact_key: "security_review_iterations",
                  exit_verdicts: %w[approved skipped],
                  cancellation_reason: "security_review_approved"
                }),
      Entry.new(kind: "review_panel_collect", handler: "ReviewPanelCollect", label: "Aggregate review panel", style: "bg-rose-100 text-rose-700", agentic: false,
                repair_semantics: :deterministic_idempotent,
                runtime_inserted: true,
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE),
      Entry.new(kind: "summarize",          handler: "Summarize",          label: "Summarize",                  style: "bg-indigo-100 text-indigo-700", agentic: true,
                agent_role: AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
                required_mcp_tools: %w[submit_summary]),
      Entry.new(kind: "test_plan",          handler: "TestPlan",           label: "Test plan",                  style: "bg-sky-100 text-sky-700",     agentic: true,
                agent_role: AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
                required_mcp_tools: %w[submit_test_plan],
                skip_if_artifact: "test_plan"),
      Entry.new(kind: "pr_open",            handler: "PrOpen",             label: "Open PR",                    style: "bg-emerald-100 text-emerald-700", agentic: false,
                repair_semantics: :publication,
                reconcile_strategy: :pr_open),
      Entry.new(kind: "post_implementation_review", handler: "PostImplementationReview", label: "Review notes", style: "bg-amber-100 text-amber-700", agentic: true,
                dynamic_required_mcp_tools: ->(job:, workflow:, run:) {
                  PostImplementationReviewRequiredMcpTools.call(job: job, workflow: workflow, run: run)
                },
                fail_policy: :advance,
                resource_profile_fallback_step_kinds: %w[implement respond coding_handoff_fix]),
      Entry.new(kind: "respond",            handler: "Respond",            label: "Address feedback",           style: "bg-cyan-100 text-cyan-700",   agentic: true),
      Entry.new(kind: "summarize_amend",    handler: "SummarizeAmend",     label: "Summarize",                  style: "bg-indigo-100 text-indigo-700", agentic: true,
                agent_role: AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
                required_mcp_tools: %w[submit_summary]),
      Entry.new(kind: "refresh_job_metadata", handler: "RefreshJobMetadata", label: "Refresh metadata",          style: "bg-purple-100 text-purple-700", agentic: true,
                agent_role: AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
                required_mcp_tools: %w[submit_job_metadata]),
      Entry.new(kind: "push",               handler: "Push",               label: "Push",                       style: "bg-emerald-100 text-emerald-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "push_agent_rebase",  handler: "PushAgentRebase",    label: "Resolve push rebase",       style: "bg-teal-100 text-teal-700",   agentic: true,
                agent_role: AgentRole::WORKFLOW_REBASE_CONFLICT),
      Entry.new(kind: "push_after_rebase",  handler: "PushAfterRebase",    label: "Push rebased branch",       style: "bg-emerald-100 text-emerald-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "stack_base_agent_rebase", handler: "StackBaseAgentRebase", label: "Resolve stack base rebase", style: "bg-teal-100 text-teal-700", agentic: true,
                agent_role: AgentRole::WORKFLOW_REBASE_CONFLICT),
      Entry.new(kind: "analyze_and_fix",    handler: "AnalyzeAndFix",      label: "Fix CI failures",            style: "bg-red-100 text-red-700",     agentic: true,
                advance_handler: "CiRepair::NonActionableDiagnosis"),
      Entry.new(kind: "auto_rebase",        handler: "AutoRebase",         label: "Auto-rebase",                style: "bg-teal-100 text-teal-700",   agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "base_refresh_rebase", handler: "BaseRefreshRebase", label: "Refresh checkpoint base", style: "bg-teal-100 text-teal-700", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "publish_source_snapshot", handler: "PublishSourceSnapshot", label: "Publish source snapshot", style: "bg-emerald-100 text-emerald-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "agent_rebase",       handler: "AgentRebase",        label: "Agent rebase",               style: "bg-teal-100 text-teal-700",   agentic: true,
                agent_role: AgentRole::WORKFLOW_REBASE_CONFLICT),
      Entry.new(kind: "force_push",         handler: "ForcePush",          label: "Force-push",                 style: "bg-amber-100 text-amber-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "promotion_assemble", handler: "PromotionAssemble",  label: "Assemble promotion",         style: "bg-fuchsia-100 text-fuchsia-700", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "promotion_repair",   handler: "PromotionRepair",    label: "Promotion repair",           style: "bg-fuchsia-100 text-fuchsia-700", agentic: true),
      Entry.new(kind: "promotion_publish",  handler: "PromotionPublish",   label: "Publish promotion",          style: "bg-fuchsia-100 text-fuchsia-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "hotfix_sync_assemble", handler: "HotfixSyncAssemble", label: "Assemble hotfix sync",     style: "bg-fuchsia-200 text-fuchsia-800", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "hotfix_sync_repair", handler: "HotfixSyncRepair",   label: "Hotfix sync repair",         style: "bg-fuchsia-200 text-fuchsia-800", agentic: true),
      Entry.new(kind: "hotfix_sync_publish", handler: "HotfixSyncPublish", label: "Publish hotfix sync",        style: "bg-fuchsia-200 text-fuchsia-800", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "upstream_export_publish", handler: "UpstreamExportPublish", label: "Publish upstream export", style: "bg-fuchsia-300 text-fuchsia-900", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "stack_auto_rebase",  handler: "StackAutoRebase",    label: "Stack auto-rebase",         style: "bg-teal-100 text-teal-700",   agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "stack_agent_rebase", handler: "StackAgentRebase",   label: "Stack agent rebase",        style: "bg-teal-100 text-teal-700",   agentic: true,
                agent_role: AgentRole::WORKFLOW_REBASE_CONFLICT),
      Entry.new(kind: "stack_force_push",   handler: "StackForcePush",     label: "Stack force-push",          style: "bg-amber-100 text-amber-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "mergeability_preflight", handler: "MergeabilityPreflight", label: "Mergeability preflight", style: "bg-sky-100 text-sky-700", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "speculative_landing_build", handler: "SpeculativeLandingBuild", label: "Build speculative landing", style: "bg-emerald-100 text-emerald-700", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "speculative_merge_train_build", handler: "SpeculativeMergeTrainBuild", label: "Build speculative train", style: "bg-emerald-100 text-emerald-800", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "builder_fanout",     handler: "BuilderFanout",      label: "Build hot targets",          style: "bg-emerald-100 text-emerald-700", agentic: false,
                fail_policy: :advance,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "grade",              handler: "Grade",              label: "Grade",                      style: "bg-violet-100 text-violet-700", agentic: false,
                fail_policy: :loop_iteration,
                repair_semantics: :deterministic_idempotent,
                triggers_auto_approval: true),
      Entry.new(kind: "grader",             handler: "Grader",             label: "Grader",                     style: "bg-violet-100 text-violet-700", agentic: false,
                fail_policy: :advance,
                repair_semantics: :deterministic_idempotent,
                outcome_override_collector_kind: "grader_collect",
                runtime_inserted: true,
                resource_profile_grader_name_key: "name",
                placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT),
      Entry.new(kind: "grader_fanout",      handler: "GraderFanout",       label: "Plan graders",               style: "bg-violet-100 text-violet-700", agentic: false,
                repair_semantics: :deterministic_idempotent,
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
                resource_profile_step_kinds: %w[grader_fanout grader],
                resource_profile_default_overrides: {
                  duration_seconds: 60,
                  process_attributed_duration_seconds: 60,
                  process_attributed_cpu_percent: 5.0,
                  cpu_pressure: 5.0,
                  io_pressure: 5.0,
                  memory_used_percent: 20.0,
                  timeout_rate: 0.0,
                  failure_rate: 0.0
                }),
      Entry.new(kind: "grader_collect",     handler: "GraderCollect",      label: "Aggregate graders",          style: "bg-violet-100 text-violet-700", agentic: false,
                fail_policy: :loop_iteration,
                repair_semantics: :deterministic_idempotent,
                triggers_auto_approval: true,
                waits_for_terminal_step_kind: "grader",
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE),
      Entry.new(kind: "apply_suggestions",  handler: "ApplySuggestions",   label: "Apply suggestions",         style: "bg-lime-100 text-lime-700",   agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "landing_fix",        handler: "LandingFix",         label: "Final fix",                  style: "bg-blue-100 text-blue-700",   agentic: true),
      Entry.new(kind: "coding_handoff_fix", handler: "CodingHandoffFix",   label: "Repair handoff",            style: "bg-blue-100 text-blue-700",   agentic: true),
      Entry.new(kind: "local_mode_handoff_fix", handler: "LocalModeHandoffFix", label: "Repair handoff",        style: "bg-blue-100 text-blue-700",   agentic: true),
      Entry.new(kind: "auto_merge",         handler: "AutoMerge",          label: "Auto-merge",                 style: "bg-green-100 text-green-700", agentic: false,
                repair_semantics: :publication,
                reconcile_strategy: :auto_merge),
      Entry.new(kind: "external_pr_merge",  handler: "ExternalPrMerge",    label: "Merge external PR",          style: "bg-green-100 text-green-700", agentic: false,
                repair_semantics: :publication,
                reconcile_strategy: :external_pr_merge),
      Entry.new(kind: "merge_train_assemble", handler: "MergeTrainAssemble", label: "Assemble train",          style: "bg-green-100 text-green-800", agentic: false,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "merge_train_build",  handler: "MergeTrainBuild",    label: "Build integration branch",  style: "bg-green-100 text-green-800", agentic: true,
                repair_semantics: :rebuild),
      Entry.new(kind: "merge_train_reconcile", handler: "MergeTrainReconcile", label: "Reconcile train",       style: "bg-teal-100 text-teal-700",   agentic: true),
      Entry.new(kind: "merge_train_agent", handler: "MergeTrainAgent", label: "Repair train",                 style: "bg-teal-100 text-teal-700",   agentic: true),
      Entry.new(kind: "merge_train_multisect_prepare", handler: "MergeTrainMultisectPrepare", label: "Prepare multisect", style: "bg-amber-100 text-amber-800", agentic: false,
                repair_semantics: :deterministic_idempotent,
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE),
      Entry.new(kind: "merge_train_multisect_evaluate", handler: "MergeTrainMultisectEvaluate", label: "Evaluate multisect section", style: "bg-amber-100 text-amber-800", agentic: false,
                repair_semantics: :deterministic_idempotent,
                runtime_inserted: true,
                placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT),
      Entry.new(kind: "merge_train_multisect_collect", handler: "MergeTrainMultisectCollect", label: "Narrow multisect", style: "bg-amber-100 text-amber-800", agentic: false,
                repair_semantics: :deterministic_idempotent,
                waits_for_terminal_step_kind: "merge_train_multisect_evaluate",
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE),
      Entry.new(kind: "merge_train_land",   handler: "MergeTrainLand",     label: "Land Epic",                  style: "bg-green-100 text-green-800", agentic: false,
                repair_semantics: :publication,
                reconcile_strategy: :merge_train_land),
      Entry.new(kind: "merge_train_rebase", handler: "MergeTrainRebase",   label: "Rebase integration branch", style: "bg-teal-100 text-teal-700",   agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "merge_train_agent_rebase", handler: "MergeTrainAgentRebase", label: "Resolve train rebase", style: "bg-teal-100 text-teal-700", agentic: true,
                agent_role: AgentRole::WORKFLOW_REBASE_CONFLICT),
      Entry.new(kind: "merge_train_land_after_rebase", handler: "MergeTrainLandAfterRebase", label: "Land Epic after rebase", style: "bg-green-100 text-green-800", agentic: false,
                repair_semantics: :publication,
                reconcile_strategy: :merge_train_land),
      Entry.new(kind: "manual",             handler: "Manual",             label: "Manual",                     style: "bg-gray-100 text-gray-700",   agentic: true),
      Entry.new(kind: "manual_agentic_run", handler: "ManualAgenticRun",   label: "Manual agentic run",         style: "bg-fuchsia-100 text-fuchsia-700", agentic: true),
      Entry.new(kind: "break_glass_repair", handler: "ManualAgenticRun", label: "Break-glass repair", style: "bg-fuchsia-100 text-fuchsia-700", agentic: true,
                required_toolchain: "gh_broker", agent_role: AgentRole::WORKFLOW_BREAK_GLASS_REPAIR, worker_checks: [ { name: "gh" } ]),
      Entry.new(kind: "dependency_audit",   handler: "DependencyAudit",   label: "Dependency audit",           style: "bg-orange-100 text-orange-700", agentic: false,
                fail_policy: :advance,
                repair_semantics: :deterministic_idempotent),
      Entry.new(kind: "dependency_audit_pr_comment", handler: "DependencyAuditPrComment", label: "Post dependency audit comment", style: "bg-orange-100 text-orange-700", agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "auto_close",         handler: "AutoClose",          label: "Auto-close",                style: "bg-gray-100 text-gray-500",     agentic: false,
                repair_semantics: :publication),
      Entry.new(kind: "preflight_grader",         handler: "PreflightGrader",         label: "Preflight grader",         style: "bg-gray-100 text-gray-500",     agentic: false,
                fail_policy: :advance,
                repair_semantics: :deterministic_idempotent,
                outcome_override_collector_kind: "preflight_grader_collect",
                resource_profile_grader_name_key: "name",
                placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT),
      Entry.new(kind: "preflight_grader_fanout",  handler: "PreflightGraderFanout",  label: "Plan preflight graders",   style: "bg-violet-100 text-violet-700", agentic: false,
                repair_semantics: :deterministic_idempotent,
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
                resource_profile_step_kinds: %w[preflight_grader_fanout preflight_grader],
                resource_profile_default_overrides: {
                  duration_seconds: 60,
                  process_attributed_duration_seconds: 60,
                  process_attributed_cpu_percent: 5.0,
                  cpu_pressure: 5.0,
                  io_pressure: 5.0,
                  memory_used_percent: 20.0,
                  timeout_rate: 0.0,
                  failure_rate: 0.0
                }),
      Entry.new(kind: "preflight_grader_collect", handler: "PreflightGraderCollect", label: "Preflight grader check",   style: "bg-violet-100 text-violet-700", agentic: false,
                repair_semantics: :deterministic_idempotent,
                waits_for_terminal_step_kind: "preflight_grader",
                placement_policy: Step::PlacementPolicy::CONTROL_PLANE),
      # No repair_semantics override: falls back to :operator_review (the
      # non-agentic default). A deploy command isn't guaranteed idempotent
      # the way prepare/format/grader commands are, so a failure here
      # should surface for a human to look at rather than auto-retry.
      Entry.new(kind: "deploy",             handler: "Deploy",             label: "Deploy",                     style: "bg-sky-100 text-sky-700",     agentic: false)
    ].freeze

    # Plugins that own a workflow contribute their own step kinds through
    # :workflow_kinds; see Syrus::KindRegistry.
    REGISTRY = Syrus::KindRegistry.new(
      built_in: BUILT_IN_ENTRIES, entry_class: Entry, provider_method: :step_kinds
    )

    def self.entries = REGISTRY.entries
    def self.by_kind = REGISTRY.by_key

    module_function

    def values
      REGISTRY.derive(:values) { |entries| entries.map(&:kind).uniq.freeze }
    end

    def agentic_values
      REGISTRY.derive(:agentic_values) { |entries| entries.select(&:agentic).map(&:kind).freeze }
    end

    def fetch(kind)
      by_kind.fetch(kind.to_s) do
        raise ArgumentError, "unknown step kind=#{kind.inspect}"
      end
    end

    def handler_for(kind)
      fetch(kind).handler_class
    end

    # A persisted plugin step can outlive the process that provides its kind.
    # Recovery must fail closed to an operator decision instead of raising
    # while the Job page or reconciler is trying to inspect it.
    def recovery_handler_for(kind)
      handler_for(kind)
    rescue ArgumentError, NameError
      unavailable_recovery_handler
    end

    # Built on first use, never while this file loads. Subclassing Steps::Base
    # here at load time autoloaded Steps, whose first line reads
    # Step::Kind.registry before this module had defined it. Whatever touched
    # Step first then raised NoMethodError -- the worker's MCP daemon prewarm,
    # which runs before eager loading, so every worker served its first agent
    # Run a cold daemon that answered health checks too slowly to be used.
    def unavailable_recovery_handler
      @unavailable_recovery_handler ||= Class.new(Steps::Base) do
        def self.recovery_for(*) = Steps::Base::UNDECLARED
      end
    end
    private_class_method :unavailable_recovery_handler

    def registry
      by_kind.transform_values(&:handler).freeze
    end

    # The fail_policy stated in the shared action set (workflow-engine-v3
    # primitive B). :default is not an action -- it means "no step-kind opinion",
    # so the resolver's later tiers decide.
    FAIL_POLICY_ACTIONS = { advance: :advance, loop_iteration: :retry_step }.freeze

    # Step kinds materialized at run time rather than described by a template.
    def runtime_inserted_kinds
      entries.select(&:runtime_inserted).map(&:kind).freeze
    end

    # The reviewer step kinds that end their loop by verdict.
    def review_gate_kinds
      entries.select(&:review_gate).map(&:kind).freeze
    end

    def review_gate_for(kind)
      fetch(kind).review_gate
    rescue ArgumentError
      nil
    end

    # An unknown kind (its plugin is not loaded on this process) has no
    # step-kind opinion, like an unknown kind's label or review gate: failing
    # or cancelling its Step must not raise in the cascade.
    def remediation_for(kind)
      action = FAIL_POLICY_ACTIONS[fetch(kind).fail_policy]
      return nil unless action

      Remediation[action, source: :template_override]
    rescue ArgumentError
      nil
    end

    def label_for(kind)
      fetch(kind).label
    rescue ArgumentError
      kind.to_s.humanize
    end

    def style_for(kind)
      fetch(kind).style
    rescue ArgumentError
      nil
    end
  end
end
