# A provider session that Syrus asked to resume no longer exists, so the step
# must start a fresh session instead. Only the provider adapter names this,
# from what it knows structurally (a resume was requested, the session was not
# on disk, and the provider ended without ever starting one); it is never
# inferred from what the agent or a tool printed.
class ProviderResumeUnavailable
  OUTCOME = "agent_resume_unavailable".freeze
  CLASSIFICATION = "agent_resume_unavailable".freeze

  def self.outcome?(outcome)
    outcome.to_s == OUTCOME
  end
end
