module PendingActions
  class RepairProviderCircuitEvidence < Base
    action_key "repair_provider_circuit_evidence"
    admin_only!

    def execute
      progress!("Repairing provider circuit evidence...")
      ProviderCircuitEvidenceRepair.call(
        evidence_type: payload.fetch("evidence_type"),
        evidence_id: payload.fetch("evidence_id"),
        repair_status: payload.fetch("repair_status"),
        reason: reason,
        user: user,
        reclassify_as: payload["reclassify_as"]
      )
    end

    def execution_label
      "Repairing provider circuit evidence..."
    end

    def validate_payload(errors)
      errors.add(:payload, "evidence_type is required") if payload["evidence_type"].blank?
      errors.add(:payload, "evidence_id is required") if payload["evidence_id"].blank?
      errors.add(:payload, "repair_status is required") if payload["repair_status"].blank?
      errors.add(:reason, "is required") if reason.blank?
    end

    def action_detail
      "#{payload["evidence_type"]}: #{payload["evidence_id"]}, status: #{payload["repair_status"]}#{", reclassify as: #{payload["reclassify_as"]}" if payload["reclassify_as"].present?}"
    end

    def presentation_label
      "Repair #{payload["evidence_type"]} evidence ##{payload["evidence_id"]}"
    end

    def presentation_detail
      "Repair status: #{payload["repair_status"]}"
    end

    def repair_action? = true
  end
end
