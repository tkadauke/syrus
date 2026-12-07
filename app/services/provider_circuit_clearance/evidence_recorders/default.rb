class ProviderCircuitClearance::EvidenceRecorders::Default < ProviderCircuitClearance::EvidenceRecorder
  def record!
    ProviderAvailabilityEvidence.create!(
      user: target_user,
      provider: provider,
      status: "available",
      source: "operator_circuit_repair",
      observed_at: Time.current,
      details: ProviderAvailabilityEvidence.sanitized_details(details)
    )
  end
end
