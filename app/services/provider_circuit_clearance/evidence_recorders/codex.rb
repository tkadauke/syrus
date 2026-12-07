class ProviderCircuitClearance::EvidenceRecorders::Codex < ProviderCircuitClearance::EvidenceRecorder
  def record!
    ProviderAvailabilityEvidence.record_codex_success!(
      user: target_user,
      provider_account: target_user.default_provider_account(provider),
      source: "operator_circuit_repair",
      observed_at: Time.current,
      details: details
    )
  end
end
