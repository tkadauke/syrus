class ProviderCircuitClearance::EvidenceRecorder
  PROVIDERS = {
    "codex" => "ProviderCircuitClearance::EvidenceRecorders::Codex"
  }.freeze

  def self.for(provider)
    PROVIDERS.fetch(provider.to_s, "ProviderCircuitClearance::EvidenceRecorders::Default").constantize
  end

  def initialize(provider:, target_user:, mode:, reason:, positive_evidence:, retry_after:, repaired_by_user_id:)
    @provider = provider
    @target_user = target_user
    @mode = mode
    @reason = reason
    @positive_evidence = positive_evidence
    @retry_after = retry_after
    @repaired_by_user_id = repaired_by_user_id
  end

  def record!
    raise NotImplementedError, "#{self.class} must implement #record!"
  end

  private

  attr_reader :provider, :target_user

  def details
    {
      mode: @mode,
      reason: @reason,
      positive_evidence: @positive_evidence,
      retry_after: @retry_after&.iso8601,
      repaired_by_user_id: @repaired_by_user_id
    }
  end
end
