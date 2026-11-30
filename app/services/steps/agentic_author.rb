module Steps
  # Agent-authored steps recover on the step that owns the session and
  # workspace. Reviewers and merge-train repair agents use narrower families.
  module AgenticAuthor
    extend Base::RecoveryDeclarations
    recovery_family

    recovers :agent_gave_up_waiting, with: :resume_step, automatic: true,
             session: :resume, target: :self, guidance: :none
  end
end
