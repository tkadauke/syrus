class McpToolRegistry
  # Chat roles that may start and drive Runtime Sessions: Coding Mode, plus
  # planning and coworker chats working against an attached repository.
  # Coworkers are deliberately no different from any other chat here.
  RUNTIME_SESSION_ROLES = [ AgentRole::CHAT_CODING, AgentRole::CHAT_PLANNER, AgentRole::COWORKER_CHAT ].freeze

  ARTIFACT_WORKFLOW_ROLES = [
    AgentRole::WORKFLOW_IMPLEMENT,
    AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
    AgentRole::WORKFLOW_REBASE_CONFLICT,
    AgentRole::WORKFLOW_MANUAL
  ].freeze
  ARTIFACT_DESCRIPTOR_ROLES = (AgentRole::CHAT_ROLES + ARTIFACT_WORKFLOW_ROLES).freeze

  Entry = Data.define(
    :tool,
    :surface,
    :tier,
    :admin_only,
    :feature_flag,
    :feature_flags_by_role,
    :required_roles,
    :step_kinds,
    :capability,
    :available_if,
    :interactive_only,
    :mutation,
    :ungated,
    :approval_effect,
    :descriptor,
    :explicit_descriptor
  ) do
    def initialize(available_if: nil, approval_effect: false, **attributes)
      super(available_if: available_if, approval_effect: approval_effect, **attributes)
    end

    def tool_name
      McpToolRegistry.tool_name_for(tool)
    end

    def read_only?
      !mutation
    end

    def to_h
      {
        tool_name: tool_name,
        tool: tool,
        surface: surface,
        tier: tier,
        admin_only: admin_only,
        feature_flag: feature_flag,
        feature_flags_by_role: feature_flags_by_role,
        required_roles: required_roles,
        step_kinds: step_kinds,
        capability: capability,
        interactive_only: interactive_only,
        mutation: mutation,
        ungated: ungated,
        approval_effect: approval_effect,
        descriptor: descriptor,
        explicit_descriptor: explicit_descriptor,
        read_only: read_only?
      }
    end
  end

  class << self
    SURFACE_ENTRY_BUILDERS = {
      chat: :chat_entries,
      coworker: :coworker_entries,
      workflow: :workflow_entries,
      agent_insight: :agent_insight_entries
    }.freeze

    # The coworker surface is derived from which chat-parity participants are
    # enabled, so it must be rebuilt after plugin enablement changes. Specs
    # that toggle plugins call this; production only changes it on restart.
    def reset_coworker_surface!
      @entries = nil
      @entries_by_surface&.delete(:coworker)
    end

    def entries(surface: nil)
      return all_entries if surface.nil?

      entries_for_surface(surface.to_sym)
    end

    def tools(surface: nil, tier: nil)
      matching_entries(surface: surface, tier: tier).map(&:tool)
    end

    def entries_for_context(context, surface: nil, tier: nil)
      candidates = matching_entries(surface: surface, tier: tier)
      candidates.select { |entry| allowed_entry?(entry, context) }
    end

    def tools_for_context(context, surface: nil, tier: nil)
      entries_for_context(context, surface: surface, tier: tier).map(&:tool)
    end

    def summaries(surface: nil, tier: nil)
      matching_entries(surface: surface, tier: tier).map(&:to_h)
    end

    def coworker_grants
      [
        {
          name: "code.read",
          label: "Read repository code",
          description: "Attach read-only repository checkouts and browse source, pull requests, and Job diffs within the selected repositories.",
          default_policy: Permissions::CoworkerActions.grant_default_policy("code.read"),
          maximum_policy: "auto",
          tools: entries(surface: :coworker).select { |entry| entry.capability == :"code.read" }.map(&:tool_name),
          scope_options_callback: ->(user:) { Mcp::Tools::CoworkerRepositoryAccess.scope_options(user:) },
          scope_label_callback: ->(value) { Mcp::Tools::CoworkerRepositoryAccess.scope_label(value) },
          valid_scope_callback: ->(value, user:) { Mcp::Tools::CoworkerRepositoryAccess.valid_scope?(value, user:) }
        },
        {
          name: "ops.read_logs",
          label: "Read operational observability",
          description: "Read redacted operational logs, worker and queue diagnostics, admission evidence, exception events, browser errors, and performance traces.",
          default_policy: Permissions::CoworkerActions.grant_default_policy("ops.read_logs"),
          maximum_policy: "auto",
          tools: entries(surface: :coworker).select { |entry| entry.capability == :"ops.read_logs" }.map(&:tool_name),
          scope_options_callback: nil,
          scope_label_callback: nil,
          valid_scope_callback: nil
        },
        {
          name: "syrus.jobs",
          label: "Act on visible Jobs",
          description: "Submit targeted feedback to eligible Jobs in repositories visible to the coworker.",
          default_policy: "confirm",
          maximum_policy: "confirm",
          tools: entries(surface: :coworker).select { |entry| entry.capability == :"syrus.jobs" }.map(&:tool_name),
          scope_options_callback: nil,
          scope_label_callback: nil,
          valid_scope_callback: nil
        }
      ]
    end

    def entry_for(tool)
      entries.find { |entry| entry.tool == tool }
    end

    def tool_name_for(tool)
      raw = if tool.respond_to?(:tool_name) && tool.tool_name.present?
        tool.tool_name
      elsif tool.respond_to?(:name) && tool.name.present? && tool.name != "Class"
        tool.name
      elsif tool.class.name.present?
        tool.class.name
      else
        tool.to_s
      end

      raw.to_s.demodulize.sub(/Tool\z/, "").underscore.presence || "unknown"
    end

    def capability_permitted?(context, capability)
      surfaces_for_context(context).any? do |surface|
        entries(surface: surface).any? do |entry|
          entry.capability == capability.to_sym &&
            allowed_entry?(entry, context)
        end
      end
    end

    def tool_permitted?(context, tool)
      surfaces_for_context(context).any? do |surface|
        entries(surface: surface).any? do |entry|
          entry.tool == tool && allowed_entry?(entry, context)
        end
      end
    end

    private

    def all_entries
      @entries ||= SURFACE_ENTRY_BUILDERS.keys.flat_map { |surface| entries_for_surface(surface) }.freeze
    end

    def entries_for_surface(surface)
      builder = SURFACE_ENTRY_BUILDERS.fetch(surface)
      (@entries_by_surface ||= {})[surface] ||= send(builder).freeze
    end

    def surfaces_for_context(context)
      return [ :coworker ] if context.role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])
      return [ :chat ] if context.chat?
      return [ :workflow, :agent_insight ] if context.run?

      []
    end

    def matching_entries(surface:, tier:)
      entries(surface: surface).select do |entry|
        (surface.nil? || entry.surface == surface.to_sym) &&
          (tier.nil? || entry.tier == tier.to_sym)
      end
    end

    def allowed_entry?(entry, context)
      return false unless surface_allowed?(entry, context)
      return false if entry.admin_only && !context.user.admin?
      return false if entry.interactive_only && !context.interactive
      return false if entry.available_if && !entry.available_if.call(context)
      return false unless feature_allowed?(entry, context)
      return false if entry.required_roles.any? && !entry.required_roles.include?(context.role)
      return false if entry.step_kinds.any? && !entry.step_kinds.include?(context.run&.step&.kind.to_s)

      true
    end

    def feature_allowed?(entry, context)
      role_feature_flag = entry.feature_flags_by_role&.fetch(context.role, nil)
      return Feature.public_send("#{role_feature_flag}_enabled?") if role_feature_flag
      return Feature.public_send("#{entry.feature_flag}_enabled?") if entry.feature_flag

      true
    end

    def surface_allowed?(entry, context)
      if context.chat?
        entry.surface == :chat && AgentRole::CHAT_ROLES.include?(context.role) ||
          entry.surface == :coworker && context.role == AgentRole::COWORKER_CHAT
      elsif context.run?
        entry.surface == :workflow && AgentRole::WORKFLOW_ROLES.include?(context.role) ||
          entry.surface == :agent_insight && context.role == AgentRole::AGENT_INSIGHT ||
          entry.surface == :coworker && context.role == AgentRole::COWORKER
      else
        false
      end
    end

    def chat_entries
      [
        ingestion_chat(Mcp::Tools::AttachRepositoryTool, mutation: true),
        ingestion_chat(Mcp::Tools::DetachRepositoryTool, mutation: true),
        mutation_chat(Mcp::Tools::ProposeEpicTool, mutation: true),
        mutation_chat(Mcp::Tools::ProposeJobTool, mutation: true),
        mutation_chat(Mcp::Tools::ProposeEpicWithJobsTool, mutation: true),
        read_chat(Mcp::Tools::ListProposalsTool),
        mutation_chat(Mcp::Tools::DeleteProposalTool, mutation: true),
        read_chat(Mcp::Tools::ListPendingActionsTool),
        mutation_chat(Mcp::Tools::WithdrawPendingActionTool, mutation: true, default_policy: :allow),
        permission_management_chat(Mcp::Tools::ListPermissionsTool),
        permission_management_chat(Mcp::Tools::RequestPermissionTool, mutation: true, ungated: true),
        permission_management_chat(Mcp::Tools::ExplainPermissionTool),
        permission_management_chat(Mcp::Tools::GrantPermissionTool, mutation: true),
        permission_management_chat(Mcp::Tools::DenyPermissionTool, mutation: true),
        permission_management_chat(Mcp::Tools::RevokePermissionTool, mutation: true),
        permission_management_chat(Mcp::Tools::CreatePermissionLeaseTool, mutation: true),
        permission_management_chat(Mcp::Tools::RevokePermissionLeaseTool, mutation: true),
        permission_management_chat(Mcp::Tools::ApplyPermissionPresetTool, mutation: true),
        permission_management_chat(Mcp::Tools::CancelAuthorizationRequestTool, mutation: true),
        mutation_chat(Mcp::Tools::SetBookmarkTool, mutation: true, default_policy: :allow),
        read_chat(Mcp::Tools::ListJobsTool),
        read_chat(Mcp::Tools::SearchJobsTool),
        read_chat(Mcp::Tools::ReadJobTool),
        workflow_outcome_override_chat(Mcp::Tools::InspectWorkflowOutcomeOverridesTool),
        workflow_outcome_override_chat(Mcp::Tools::RequestWorkflowOutcomeOverrideTool, mutation: true, approval_effect: true),
        read_chat(Mcp::Tools::ListOpenAgentQuestionsTool),
        mutation_chat(Mcp::Tools::AnswerAgentQuestionTool, mutation: true),
        mutation_chat(Mcp::Tools::OverrideJobPlannedExecutionTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ReadProviderRoutingRulesTool, tier: :deferred),
        read_chat(Mcp::Tools::ExplainProviderRoutingTool, tier: :deferred),
        mutation_chat(Mcp::Tools::MutateProviderRoutingRulesTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ListEpicsTool),
        read_chat(Mcp::Tools::ReadEpicTool),
        lifecycle_chat(Mcp::Tools::ApproveJobTool, mutation: true),
        lifecycle_chat(Mcp::Tools::CloseJobTool, mutation: true),
        lifecycle_chat(Mcp::Tools::UnlandJobTool, feature_flag: :unlanding, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::UnlandEpicTool, feature_flag: :unlanding, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::RetryJobTool, mutation: true),
        lifecycle_chat(Mcp::Tools::BaseRefreshRetryJobTool, mutation: true),
        mutation_chat(Mcp::Tools::SetJobPriorityTool, mutation: true),
        read_chat(Mcp::Tools::RepoInfoTool),
        lifecycle_chat(Mcp::Tools::SubmitChatFeedbackTool, mutation: true, approval_effect: true,
          capability: "syrus.jobs", descriptor_roles: AgentRole::CHAT_ROLES + [ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ],
          descriptor_default_policies: AgentRole::CHAT_ROLES.index_with { :allow }),
        mutation_chat(Mcp::Tools::RenameChatTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::PinChatTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::UnpinChatTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::SuggestNextStepTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::AskUserQuestionTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::DismissChatEventTool, mutation: true, default_policy: :allow, ungated: true),
        mutation_chat(Mcp::Tools::MarkGoalCompletedTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::MarkGoalBlockedTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::StartLoopTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::PauseLoopTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::ResumeLoopTool, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::StopLoopTool, mutation: true, default_policy: :allow),
        read_chat(Mcp::Tools::ListLoopsTool),
        mutation_chat(Mcp::Tools::ResetWorkspaceTool, feature_flag: :coding_mode, required_roles: [ AgentRole::CHAT_CODING ], mutation: true),
        mutation_chat(Mcp::Tools::CancelCodingCheckoutTool, feature_flag: :coding_mode, required_roles: [ AgentRole::CHAT_CODING ], mutation: true),
        mutation_chat(Mcp::Tools::CompleteImplementStepTool,
          feature_flags_by_role: {
            AgentRole::CHAT_CODING => :coding_mode,
            AgentRole::CHAT_LOCAL => :local_mode
          },
          required_roles: [ AgentRole::CHAT_CODING, AgentRole::CHAT_LOCAL ],
          mutation: true),
        operational_chat(Mcp::Tools::EmergencyLandTool, feature_flag: :emergency_land, required_roles: [ AgentRole::CHAT_CODING ], mutation: true),
        mutation_chat(Mcp::Tools::RefreshPushCredentialsTool, feature_flag: :coding_mode, required_roles: [ AgentRole::CHAT_CODING ], mutation: true),
        mutation_chat(Mcp::Tools::OpenInCodingModeTool, feature_flag: :coding_mode, required_roles: [ AgentRole::CHAT_CODING ], mutation: true),
        mutation_chat(Mcp::Tools::SubmitCodingChangesTool, feature_flag: :coding_mode, required_roles: [ AgentRole::CHAT_CODING ], mutation: true),
        read_chat(Mcp::Tools::RuntimeListSessionsTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES),
        mutation_chat(Mcp::Tools::RuntimeStartTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        read_chat(Mcp::Tools::RuntimeStatusTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES),
        mutation_chat(Mcp::Tools::RuntimeBuildOrReloadTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        mutation_chat(Mcp::Tools::RuntimeLaunchTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        mutation_chat(Mcp::Tools::RuntimeSnapshotTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        read_chat(Mcp::Tools::RuntimeInspectTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES),
        read_chat(Mcp::Tools::RuntimeWaitTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES),
        read_chat(Mcp::Tools::RuntimeLogsTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES),
        mutation_chat(Mcp::Tools::RuntimeAcquireControlTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        mutation_chat(Mcp::Tools::RuntimeReleaseControlTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        mutation_chat(Mcp::Tools::RuntimeInputTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        mutation_chat(Mcp::Tools::RuntimeCaptureArtifactTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        mutation_chat(Mcp::Tools::RuntimeStopTool, feature_flag: :coding_mode, required_roles: RUNTIME_SESSION_ROLES, mutation: true),
        read_chat(Mcp::Tools::AdminOverviewTool, admin_only: true),
        read_chat(Mcp::Tools::AdminStuckJobsTool, admin_only: true),
        read_chat(Mcp::Tools::AdminQueueDetailTool, admin_only: true),
        read_chat(Mcp::Tools::AdminListProcessesTool, admin_only: true),
        read_chat(Mcp::Tools::AdminListRunsTool, admin_only: true),
        read_chat(Mcp::Tools::AdminListUsersTool, admin_only: true),
        read_chat(Mcp::Tools::AdminVersionTool, admin_only: true),
        read_chat(Mcp::Tools::ReadWorkerHealthTool, admin_only: true),
        read_chat(Mcp::Tools::OperationalDiagnosticsTools::ReadMetricsDiagnosticsTool, admin_only: true),
        read_chat(Mcp::Tools::OperationalDiagnosticsTools::ReadWorkerOccupancyTool, admin_only: true),
        read_chat(Mcp::Tools::OperationalDiagnosticsTools::ReadWorkflowTimelineTool, admin_only: true),
        read_chat(Mcp::Tools::OperationalDiagnosticsTools::ReadWorkflowWaterfallTool, admin_only: true),
        read_chat(Mcp::Tools::OperationalDiagnosticsTools::ReadAdmissionDiagnosticsTool, admin_only: true),
        read_chat(Mcp::Tools::OperationalDiagnosticsTools::DiagnoseRunQueueTool, admin_only: true),
        read_chat(Mcp::Tools::AdminReadOperationalLogsTool, admin_only: true),
        read_chat(Mcp::Tools::AdminMcpToolUsageTool, admin_only: true),
        operational_chat(Mcp::Tools::AdminMaintenanceTasksTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminKillProcessTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminReapStaleRunsTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminPausePollingTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminUnpausePollingTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminPauseRunsTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminUnpauseRunsTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminClearGithubCacheTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminPauseUserSchedulingTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminUnpauseUserSchedulingTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminRetryStepTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminCleanupWorkspaceTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdminRefreshInstallationsTool, admin_only: true, mutation: true),
        read_chat(Mcp::Tools::AdminGithubAppInstallationDiagnosticTool, admin_only: true),
        operational_chat(Mcp::Tools::ForceFailJobTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ReconcileJobStateTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ForceStateTransitionTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::CancelStaleWorkTool, admin_only: true, mutation: true),
        lifecycle_chat(Mcp::Tools::HoldJobTool, mutation: true),
        lifecycle_chat(Mcp::Tools::HoldJobRelaunchesTool, mutation: true),
        lifecycle_chat(Mcp::Tools::EjectTrainMemberTool, mutation: true),
        lifecycle_chat(Mcp::Tools::RebuildMergeTrainTool, mutation: true),
        lifecycle_chat(Mcp::Tools::ResetJobTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::RetireTerminalWorkUnitTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ReenqueueWorkTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::RepairQueueAffinityTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ForceRebaseTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::DetachJobTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::RestackEpicTool, admin_only: true, mutation: true),
        lifecycle_chat(Mcp::Tools::ForceLandingRecheckTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ManualAgenticRunTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::AdoptCurrentPrHeadTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ReplacePrBranchWithWorkflowOutputTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::RetryFromCurrentPrBranchTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::RefreshPrChecksTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::RerunCiRepairTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::MarkCiRepairNoopTool, admin_only: true, mutation: true),
        lifecycle_chat(Mcp::Tools::OverrideLandingBlockerOnceTool, admin_only: true, mutation: true),
        lifecycle_chat(Mcp::Tools::WakeLandingQueueTool, admin_only: true, mutation: true),
        read_chat(Mcp::Tools::InspectProviderCircuitTool, admin_only: true),
        operational_chat(Mcp::Tools::RepairProviderCircuitEvidenceTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::ClearProviderCircuitTool, admin_only: true, mutation: true),
        operational_chat(Mcp::Tools::WakeProviderAdmissionTool, admin_only: true, mutation: true),
        read_chat(Mcp::Tools::ReadFileTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ]),
        local_mode_chat(Mcp::Tools::WriteFileTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ], mutation: true),
        read_chat(Mcp::Tools::ListFilesTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ]),
        local_mode_chat(Mcp::Tools::RunCommandTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ], mutation: true),
        read_chat(Mcp::Tools::GitDiffTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ]),
        read_chat(Mcp::Tools::GitStatusTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ]),
        mutation_chat(Mcp::Tools::OpenInLocalModeTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ], mutation: true),
        mutation_chat(Mcp::Tools::CancelLocalModeTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ], mutation: true),
        lifecycle_chat(Mcp::Tools::CreateCodingJobTool, feature_flag: :local_mode, required_roles: [ AgentRole::CHAT_LOCAL ], mutation: true),
        mutation_chat(Mcp::Tools::UpdatePinnedContextTool, tier: :deferred, mutation: true, default_policy: :allow),
        mutation_chat(Mcp::Tools::RemovePinnedContextTool, tier: :deferred, mutation: true, default_policy: :allow),
        read_chat(Mcp::Tools::ListChatsTool, tier: :deferred),
        read_chat(Mcp::Tools::ListRepositoriesTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::GetJobDiffTool, tier: :deferred),
        mutation_chat(Mcp::Tools::UpdateJobTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ListJobWorkflowsTool, tier: :deferred),
        read_chat(Mcp::Tools::ReadWorkflowTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::ReadRunTranscriptTool, tier: :deferred),
        read_chat(Mcp::Tools::ListArtifactsTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::ReadArtifactTool, tier: :deferred),
        read_chat(Mcp::Tools::ExplainStuckJobTool, tier: :deferred),
        mutation_chat(Mcp::Tools::AssignJobToEpicTool, tier: :deferred, mutation: true),
        ingestion_chat(Mcp::Tools::ListOpenIssuesTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::ListOpenPrsTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::SearchChatsTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::ReadChatMessagesTool, tier: :deferred),
        effect_chat(Mcp::Tools::SendChatMessageTool, tier: :deferred, mutation: true),
        effect_chat(Mcp::Tools::SpawnChatsTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ListTagsTool, tier: :deferred),
        mutation_chat(Mcp::Tools::CreateTagTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::AddJobTagTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::RemoveJobTagTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::RebaseJobTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::ReopenJobTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::PollJobFeedbackTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::CheckJobMergeabilityTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::DelegateIssueTool, tier: :deferred, mutation: true),
        ingestion_chat(Mcp::Tools::ReadPrTool, tier: :deferred),
        lifecycle_chat(Mcp::Tools::UnapproveJobTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::RemoveJobFromEpicTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::StartEpicTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::MoveEpicToBacklogTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::ArchiveEpicTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::UpdateEpicTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::AddEpicDependencyTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::RemoveEpicDependencyTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::AddJobDependencyTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::RemoveJobDependencyTool, tier: :deferred, mutation: true),
        mutation_chat(Mcp::Tools::ReplaceJobDependencyTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ListRepoDocumentsTool, tier: :deferred),
        read_chat(Mcp::Tools::ReadRepoDocumentTool, tier: :deferred),
        effect_chat(Mcp::Tools::CreateRepoDocumentTool, tier: :deferred, mutation: true),
        effect_chat(Mcp::Tools::DeleteRepoDocumentTool, tier: :deferred, mutation: true),
        ingestion_chat(Mcp::Tools::ListChatMediaTool, tier: :deferred),
        effect_chat(Mcp::Tools::SubmitArtifactTool, tier: :deferred, mutation: true),
        effect_chat(Mcp::Tools::ScheduleWakeupTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ListWakeupsTool, tier: :deferred),
        effect_chat(Mcp::Tools::CancelWakeupTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::PauseLandingQueueTool, tier: :deferred, mutation: true),
        lifecycle_chat(Mcp::Tools::ResumeLandingQueueTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ReadQueueTool, tier: :deferred, admin_only: true),
        read_chat(Mcp::Tools::SearchSyrusDocsTool, tier: :deferred),
        read_chat(Mcp::Tools::ListDeliveryTracksTool, tier: :deferred),
        read_chat(Mcp::Tools::ResolveDeliveryPolicyTool, tier: :deferred),
        operational_chat(Mcp::Tools::SelectJobDeliveryTrackTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ListRefMovementActionsTool, tier: :deferred),
        operational_chat(Mcp::Tools::DispatchRefMovementActionTool, tier: :deferred, mutation: true),
        read_chat(Mcp::Tools::ReadRefMovementStatusTool, tier: :deferred),
        read_chat(Mcp::Tools::ClassifyPullRequestTool, tier: :deferred),
        ingestion_chat(Mcp::Tools::IngestPullRequestTool, tier: :deferred, mutation: true)
      ]
    end

    def coworker_entries
      # Installed participants, not enabled ones: entries_for_surface memoizes
      # this for the process, so it must not depend on enablement at the moment
      # it is first built. Runtime enablement is applied per request instead
      # (Mcp::Sidecar, ChatToolParity.extension_context?).
      participants = Mcp::ChatToolParity.participants
      # The chat surface this process already holds: building it again here
      # was two fifths of what every coworker surface build cost.
      shared_chat_entries = entries_for_surface(:chat).select do |entry|
        Mcp::ChatToolParity.core_entry_in_context?(entry, :coworker, participants:)
      end
      family_defaults = shared_chat_entries.group_by { |entry| entry.descriptor.capability }.transform_values do |entries|
        entries.all? do |entry|
          entry.descriptor.defaults.fetch(AgentRole::CHAT_PLANNER, :ask) == :allow &&
            Permissions::CoworkerDefaultPolicy.descriptor_auto_allowable?(entry.descriptor)
        end ? :allow : :ask
      end
      shared = shared_chat_entries.map do |entry|
        descriptor = Permissions::CapabilityDescriptorAdapter.for_coworker_parity(
          entry.descriptor, default_policy: family_defaults.fetch(entry.descriptor.capability)
        )
        coworker(entry.tool, tier: entry.tier, feature_flag: entry.feature_flag, admin_only: entry.admin_only,
          feature_flags_by_role: entry.feature_flags_by_role, available_if: entry.available_if,
          interactive_only: entry.interactive_only, mutation: entry.mutation,
          approval_effect: entry.approval_effect || pending_action_tool?(entry.tool),
          capability: entry.capability || descriptor.capability.delete_suffix("@v1"), descriptor: descriptor)
      end

      coworker_specific = [
        coworker_action(Mcp::Tools::AttachRepositoryTool, capability: "code.read", interactive_only: true, mutation: true),
        coworker_action(Mcp::Tools::DetachRepositoryTool, capability: "code.read", interactive_only: true, mutation: true),
        coworker_action(Mcp::Tools::ListRepositoryFilesTool, capability: "code.read"),
        coworker_action(Mcp::Tools::ReadRepositoryFileTool, capability: "code.read"),
        coworker_action(Mcp::Tools::SearchRepositoryCodeTool, capability: "code.read"),
        coworker_action(Mcp::Tools::GetJobDiffTool, capability: "code.read"),
        coworker_action(Mcp::Tools::ReadPrTool, capability: "code.read"),
        coworker_action(Mcp::Tools::AskUserQuestionTool, capability: "chat.message_owner", interactive_only: true, mutation: true, ungated: true),
        coworker_action(Mcp::Tools::SuggestNextStepTool, capability: "chat.message_owner", interactive_only: true, mutation: true, ungated: true),
        coworker_action(Mcp::Tools::DiscoverCoworkerCapabilitiesTool,
          tier: :deferred, capability: "chat.message_owner", ungated: true),
        coworker_action(Mcp::Tools::RequestPermissionTool,
          tier: :deferred, capability: "chat.message_owner", ungated: true, mutation: true),
        coworker_action(Mcp::Tools::SurrenderPermissionLeaseTool,
          tier: :deferred, capability: "chat.message_owner", ungated: true, mutation: true),
        coworker_action(Mcp::Tools::RequestPermissionRevocationTool,
          tier: :deferred, capability: "chat.message_owner", ungated: true, mutation: true),
        coworker_action(Mcp::Tools::ListJobsTool, capability: "syrus.read_jobs"),
        coworker_action(Mcp::Tools::SearchJobsTool, capability: "syrus.read_jobs"),
        coworker_action(Mcp::Tools::ReadJobTool, capability: "syrus.read_jobs"),
        # Proposal tools only create the owner's real confirmation cards. A
        # generic coworker gate here would ask once before asking again on the
        # proposal itself.
        coworker_action(Mcp::Tools::ProposeJobTool, capability: "syrus.propose_job", mutation: true, approval_effect: true),
        coworker_action(Mcp::Tools::ProposeEpicWithJobsTool, capability: "syrus.propose_job", mutation: true, approval_effect: true),
        coworker_action(Mcp::Tools::ListChatsTool, tier: :deferred, capability: "chats.read_shared"),
        coworker_action(Mcp::Tools::SearchChatsTool, tier: :deferred, capability: "chats.read_shared"),
        coworker_action(Mcp::Tools::ReadChatMessagesTool, tier: :deferred, capability: "chats.read_shared"),
        coworker_action(Mcp::Tools::AdminReadOperationalLogsTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::ReadWorkerHealthTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::ReadBackendExceptionEventsTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::ReadBrowserErrorEventsTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::ReadPerformanceLogEventsTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::OperationalDiagnosticsTools::ReadMetricsDiagnosticsTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::OperationalDiagnosticsTools::ReadWorkerOccupancyTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::OperationalDiagnosticsTools::ReadWorkflowTimelineTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::OperationalDiagnosticsTools::ReadWorkflowWaterfallTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::OperationalDiagnosticsTools::ReadAdmissionDiagnosticsTool, capability: "ops.read_logs"),
        coworker_action(Mcp::Tools::OperationalDiagnosticsTools::DiagnoseRunQueueTool, capability: "ops.read_logs")
      ]
      (coworker_specific + shared).uniq(&:tool_name)
    end

    def workflow_entries
      workflow_roles = AgentRole::WORKFLOW_ROLES
      summary_roles = [
        AgentRole::WORKFLOW_IMPLEMENT,
        AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
        AgentRole::WORKFLOW_REBASE_CONFLICT,
        AgentRole::WORKFLOW_MANUAL
      ]

      artifact_roles = ARTIFACT_WORKFLOW_ROLES

      visual_artifact_roles = artifact_roles + [ AgentRole::WORKFLOW_VISUAL_REVIEWER ]

      target_prepare_roles = [
        AgentRole::WORKFLOW_IMPLEMENT,
        AgentRole::WORKFLOW_REBASE_CONFLICT,
        AgentRole::WORKFLOW_MANUAL
      ]

      concern_reporting_roles = [
        AgentRole::WORKFLOW_IMPLEMENT,
        AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
        AgentRole::WORKFLOW_REBASE_CONFLICT,
        AgentRole::WORKFLOW_MANUAL
      ]

      question_roles = [
        AgentRole::WORKFLOW_IMPLEMENT,
        AgentRole::WORKFLOW_MANUAL
      ]

      metadata_roles = [
        AgentRole::WORKFLOW_SUMMARY_TEST_PLAN,
        AgentRole::WORKFLOW_MANUAL
      ]

      [
        *BreakGlass::StateTools::TOOLS.map do |tool|
          workflow_action(tool, required_roles: [ AgentRole::WORKFLOW_BREAK_GLASS_REPAIR ],
            step_kinds: [ Workflows::BreakGlassRepair.trigger_kind ], mutation: true)
        end,
        workflow_action(Mcp::Tools::ReadLiveStateTool, required_roles: workflow_roles,
          descriptor_roles: workflow_roles + [ AgentRole::AGENT_INSIGHT ]),
        workflow_action(Mcp::Tools::ReadRunWorkerHealthTool, required_roles: workflow_roles,
          descriptor_roles: workflow_roles + [ AgentRole::AGENT_INSIGHT ]),
        workflow_action(Mcp::Tools::StartPreviewTool, required_roles: workflow_roles, mutation: true),
        workflow_action(Mcp::Tools::StopPreviewTool, required_roles: workflow_roles, mutation: true),
        workflow_action(Mcp::Tools::ReadPreviewLogTool, required_roles: workflow_roles),
        # Reviewers only see a diff (and, for visual review, a running preview)
        # and cannot distinguish real main-branch regressions from transient
        # infrastructure failures, so granting these would produce false quorum
        # signals.
        workflow_action(Mcp::Tools::ReportCannotProceedTool, capability: :report_cannot_proceed, required_roles: concern_reporting_roles, mutation: true),
        workflow_action(Mcp::Tools::AskOperatorQuestionTool, capability: :ask_user_question,
          required_roles: question_roles,
          step_kinds: %w[implement respond analyze_and_fix manual], mutation: true),
        workflow_action(Mcp::Tools::RecordIsolatedReproTool, required_roles: concern_reporting_roles, mutation: true),
        workflow_action(Mcp::Tools::SubmitSummaryTool, capability: :submit_summary, required_roles: summary_roles, mutation: true),
        workflow_action(Mcp::Tools::SubmitTestPlanTool, capability: :submit_test_plan, required_roles: summary_roles, mutation: true),
        workflow_action(Mcp::Tools::SubmitReportTool, capability: :submit_report, required_roles: summary_roles, step_kinds: %w[submit_report], mutation: true),
        workflow_action(Mcp::Tools::InvestigationProposeJobTool, capability: :propose_job, required_roles: [
          AgentRole::WORKFLOW_IMPLEMENT,
          AgentRole::WORKFLOW_SUMMARY_TEST_PLAN
        ], step_kinds: %w[investigate submit_report implement respond analyze_and_fix], mutation: true),
        workflow_action(Mcp::Tools::SearchJobsTool, required_roles: workflow_roles),
        workflow_action(Mcp::Tools::ListJobsTool, required_roles: workflow_roles),
        workflow_action(Mcp::Tools::ListOpenPrsTool, required_roles: workflow_roles),
        workflow_action(Mcp::Tools::ReadPrTool, required_roles: workflow_roles),
        workflow_action(Mcp::Tools::ListCiChecksTool, required_roles: workflow_roles),
        workflow_action(Mcp::Tools::ReadCiLogTool, required_roles: workflow_roles),
        workflow_action(Mcp::Tools::ListOpenIssuesTool, required_roles: workflow_roles),
        effect_workflow(SyrusMcp::SubmitArtifactTool, capability: :submit_artifact, required_roles: artifact_roles, mutation: true),
        workflow_action(SyrusMcp::RunTargetPrepareTool, capability: :run_target_prepare, required_roles: target_prepare_roles, mutation: true),
        # Only the implementing agent may add work to its own workflow, and
        # WorkflowPatch bounds what "add" means (workflow-engine-v3 A7).
        workflow_action(SyrusMcp::PatchWorkflowTool, capability: :patch_workflow, required_roles: [
          AgentRole::WORKFLOW_IMPLEMENT,
          AgentRole::WORKFLOW_MANUAL
        ], mutation: true),
        workflow_action(SyrusMcp::SubmitVisualArtifactTool, capability: :submit_visual_artifact, required_roles: visual_artifact_roles, mutation: true),
        workflow_action(SyrusMcp::ListArtifactsTool, required_roles: visual_artifact_roles),
        workflow_action(SyrusMcp::ReadArtifactTool, required_roles: visual_artifact_roles),
        workflow_action(Mcp::Tools::RuntimeInspectTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?)),
        workflow_action(Mcp::Tools::RuntimeWaitTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?)),
        workflow_action(Mcp::Tools::RuntimeAcquireControlTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?), mutation: true),
        workflow_action(Mcp::Tools::RuntimeReleaseControlTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?), mutation: true),
        workflow_action(Mcp::Tools::RuntimeInputTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?), mutation: true),
        workflow_action(Mcp::Tools::RuntimeSnapshotTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?), mutation: true),
        workflow_action(Mcp::Tools::RuntimeCaptureArtifactTool, required_roles: [ AgentRole::WORKFLOW_VISUAL_REVIEWER ], available_if: method(:runtime_tools_available?), mutation: true),
        workflow_action(Mcp::Tools::SubmitJobMetadataTool, capability: :submit_job_metadata, required_roles: metadata_roles, step_kinds: %w[refresh_job_metadata], mutation: true),
        workflow_action(Mcp::Tools::SubmitAdversarialReviewTool, capability: :submit_adversarial_review, required_roles: [
          AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER,
          AgentRole::WORKFLOW_MANUAL
        ], mutation: true),
        workflow_action(Mcp::Tools::SubmitSecurityReviewTool, capability: :submit_security_review, required_roles: [
          AgentRole::WORKFLOW_SECURITY_REVIEWER,
          AgentRole::WORKFLOW_MANUAL
        ], mutation: true),
        workflow_action(Mcp::Tools::SubmitVisualReviewTool, capability: :submit_visual_review, required_roles: [
          AgentRole::WORKFLOW_VISUAL_REVIEWER,
          AgentRole::WORKFLOW_MANUAL
        ], mutation: true)
      ]
    end

    def agent_insight_entries
      shared_observer_roles = AgentRole::WORKFLOW_ROLES + [ AgentRole::AGENT_INSIGHT ]
      [
        entry(Mcp::Tools::ReadLiveStateTool, surface: :agent_insight,
          descriptor: Permissions::WorkflowActions.descriptor_for("read_live_state", required_roles: shared_observer_roles)),
        entry(Mcp::Tools::ReadRunWorkerHealthTool, surface: :agent_insight,
          descriptor: Permissions::WorkflowActions.descriptor_for("read_run_worker_health", required_roles: shared_observer_roles))
      ]
    end

    def chat(tool, tier: :essential, **metadata)
      entry(tool, surface: :chat, tier: tier, **metadata)
    end

    def workflow(tool, **metadata)
      entry(tool, surface: :workflow, **metadata)
    end

    def workflow_action(tool, **metadata)
      descriptor_roles = metadata.delete(:descriptor_roles) || metadata.fetch(:required_roles)
      descriptor = Permissions::WorkflowActions.descriptor_for(
        tool_name_for(tool), required_roles: descriptor_roles
      )
      workflow(tool, **metadata, descriptor:)
    end

    # Core coworker tools take their descriptor, and therefore their default
    # policy, from Permissions::CoworkerActions.
    def coworker_action(tool, **metadata)
      descriptor = Permissions::CoworkerActions.descriptor_for(tool_name_for(tool))
      coworker(tool, **metadata, descriptor:)
    end

    def coworker(tool, tier: :essential, **metadata)
      metadata[:required_roles] ||= [ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ]
      entry(tool, surface: :coworker, tier: tier, **metadata)
    end

    def pending_action_tool?(tool)
      PendingActions.registered?(tool_name_for(tool))
    end

    def lifecycle_chat(tool, **metadata)
      roles = metadata.delete(:descriptor_roles) || metadata[:required_roles].presence || AgentRole::CHAT_ROLES
      shared_roles = (Array(roles) + [ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ]).uniq
      default_policies = metadata.delete(:descriptor_default_policies) || {}
      descriptor = Permissions::JobLifecycle.descriptor_for(
        tool_name_for(tool), required_roles: shared_roles, default_policies:
      )
      chat(tool, **metadata, descriptor:)
    end

    def mutation_chat(tool, **metadata)
      roles = metadata.delete(:descriptor_roles) || metadata[:required_roles].presence || AgentRole::CHAT_ROLES
      descriptor = Permissions::ChatMutationActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      chat(tool, **metadata, descriptor:)
    end

    def operational_chat(tool, **metadata)
      roles = metadata[:required_roles].presence || AgentRole::CHAT_ROLES
      descriptor = Permissions::OperationalActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      chat(tool, **metadata, descriptor:)
    end

    def workflow_outcome_override_chat(tool, **metadata)
      roles = metadata[:required_roles].presence || (AgentRole::CHAT_ROLES + [ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])
      descriptor = Permissions::WorkflowOutcomeOverrideActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      chat(tool, **metadata, descriptor:)
    end

    def read_chat(tool, **metadata)
      roles = metadata[:required_roles].presence || AgentRole::CHAT_ROLES
      descriptor = Permissions::ChatReadActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      chat(tool, **metadata, descriptor:)
    end

    def local_mode_chat(tool, **metadata)
      descriptor = Permissions::LocalModeActions.descriptor_for(tool_name_for(tool), required_roles: metadata[:required_roles])
      chat(tool, **metadata, descriptor:)
    end

    def ingestion_chat(tool, **metadata)
      roles = metadata[:required_roles].presence || AgentRole::CHAT_ROLES
      descriptor = Permissions::IngestionActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      chat(tool, **metadata, descriptor:)
    end

    def effect_chat(tool, **metadata)
      roles = metadata[:required_roles].presence || AgentRole::CHAT_ROLES
      roles = ARTIFACT_DESCRIPTOR_ROLES if tool_name_for(tool) == "submit_artifact"
      descriptor = Permissions::EffectActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      chat(tool, **metadata, descriptor:)
    end

    def effect_workflow(tool, **metadata)
      roles = metadata[:required_roles].presence || AgentRole::WORKFLOW_ROLES
      roles = ARTIFACT_DESCRIPTOR_ROLES if tool_name_for(tool) == "submit_artifact"
      descriptor = Permissions::EffectActions.descriptor_for(tool_name_for(tool), required_roles: roles)
      workflow(tool, **metadata, descriptor:)
    end

    # `ungated` is read by Mcp::CoworkerToolCatalog but was never consulted on
    # the chat surface, so request_permission -- registered ungated -- still
    # inherited `mutation ? :ask`. An agent then needed approval in order to
    # ask for approval, which is not a gate anyone can pass. Honouring the
    # flag here makes it mean on this surface what it already means on the
    # other one.
    def permission_management_chat(tool, mutation: false, ungated: false)
      descriptor = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
        tool_name: tool_name_for(tool),
        capability: "syrus.permissions",
        mutation: mutation,
        required_roles: AgentRole::CHAT_ROLES,
        default_policy: (:allow if ungated)
      )
      chat(tool, tier: :deferred, mutation:, ungated:, descriptor:)
    end

    def entry(tool, surface:, tier: nil, admin_only: false, feature_flag: nil, feature_flags_by_role: nil,
              required_roles: [], step_kinds: [], capability: nil, available_if: nil, interactive_only: false, mutation: false, ungated: false,
              approval_effect: false,
              descriptor: nil, default_policy: nil)
      tool_name = tool_name_for(tool)
      explicit_descriptor = descriptor.present?
      resolved_descriptor = if descriptor
        Permissions::CapabilityDescriptorAdapter.for_registry_entry(
          tool_name: tool_name,
          capability: capability,
          mutation: mutation,
          required_roles: required_roles,
          admin_only: admin_only,
          descriptor: descriptor,
          default_policy: default_policy
        )
      end
      resolved_descriptor = Permissions::ConsequenceClassification.apply(resolved_descriptor, tool_name:, surface:)
      # Invariant: a coworker tool can never silently inherit an unsafe `allow`.
      Permissions::CoworkerDefaultPolicy.validate!(resolved_descriptor) if surface.to_sym == :coworker && resolved_descriptor
      # `ungated` is the registry's view of an essential descriptor. A caller
      # that asks for an ungated tool the classification does not list gets a
      # registry that fails CapabilityRegistryValidator, not a silent bypass.
      ungated ||= resolved_descriptor&.essential? || false
      # Every registered tool carries the capability authorization layer from
      # registration, not from whichever serving path happens to wrap it
      # first (decision NY9). A serving path that forgot it -- the daemon's
      # workflow route -- let scheduled runs skip the owner's rules (F47);
      # installing it lazily also made gating depend on process history
      # (F46, Lead L3). Idempotent, and it runs before any route wrapper, so
      # the layer stays innermost.
      Mcp::Sidecar.authorize_tool(tool)
      Entry.new(
        tool: tool,
        surface: surface.to_sym,
        tier: tier&.to_sym,
        admin_only: admin_only,
        feature_flag: feature_flag&.to_sym,
        feature_flags_by_role: normalize_feature_flags_by_role(feature_flags_by_role),
        required_roles: Array(required_roles).freeze,
        step_kinds: Array(step_kinds).map(&:to_s).freeze,
        capability: capability&.to_sym,
        available_if: available_if,
        interactive_only: interactive_only,
        mutation: mutation,
        ungated: ungated,
        approval_effect: approval_effect,
        descriptor: resolved_descriptor,
        explicit_descriptor: explicit_descriptor
      )
    end

    def runtime_tools_available?(context)
      return false unless context.run&.respond_to?(:runtime_sessions)

      context.run.runtime_sessions.active.where.not(provider_key: "browser").exists?
    end

    def normalize_feature_flags_by_role(feature_flags_by_role)
      return nil if feature_flags_by_role.blank?

      feature_flags_by_role.to_h.transform_keys(&:to_s).transform_values(&:to_sym).freeze
    end
  end
end
