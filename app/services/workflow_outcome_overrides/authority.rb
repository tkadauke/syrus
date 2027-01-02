module WorkflowOutcomeOverrides
  class Authority
    def self.for_ui(user, job, candidate)
      call(user:, repository: job.repository, arguments: {
        job_id: job.id, fingerprint_digest: candidate.fingerprint.digest,
        gate_kind: candidate.gate_failure[:gate_kind], gate_identity: candidate.gate_failure[:gate_identity]
      }, role: AgentRole::CHAT_PLANNER, subject_selector_type: "interactive_chat")
    end

    def self.call(user:, arguments:, repository: nil, role:, subject_selector_type:, subject_selector_id: nil)
      descriptor = Permissions::WorkflowOutcomeOverrideActions.descriptor_for(
        "execute_workflow_outcome_override", required_roles: [ role ]
      )
      Permissions::PolicyEvaluator.new(
        descriptor:, role:, resource_scope: {},
        rules: PermissionRule.active.for_owner(user).map(&:to_policy_rule),
        context: { subject_selector_type:, subject_selector_id:,
                   subject_repository_id: repository&.id }.compact, arguments:
      ).call
    end
  end
end
