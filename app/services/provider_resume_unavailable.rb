# A provider that could not resume the session Syrus asked it to continue.
# Only a provider adapter names this, from what it observed structurally: the
# resume transcript could not be restored, or a requested resume ended in an
# error before the provider ever started a session, with no stored session to resume. It is never inferred from
# what the agent or the provider wrote.
class ProviderResumeUnavailable
  OUTCOME = "agent_resume_unavailable".freeze
  CLASSIFICATION = "agent_resume_unavailable".freeze

  # Outcomes a provider reports for a failure it could not attribute to
  # anything specific. Only these may be reinterpreted as an unavailable resume.
  GENERIC_FAILURE_OUTCOMES = %w[error error_during_execution turn_failed process_failed api_error].freeze

  def self.outcome?(outcome)
    outcome.to_s == OUTCOME
  end

  # A resume was requested, the adapter found the session's transcript nowhere
  # it could restore it from, and the provider then failed with nothing more
  # specific before reporting a session id. A generic failure of a resume whose
  # session does exist is not an unavailable resume.
  def self.failed_before_session?(resume_requested:, resume_available:, is_error:, outcome:, session_id:)
    resume_requested && !resume_available && is_error && session_id.blank? &&
      (outcome.blank? || GENERIC_FAILURE_OUTCOMES.include?(outcome.to_s))
  end
end
