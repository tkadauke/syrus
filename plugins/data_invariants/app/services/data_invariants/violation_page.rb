module DataInvariants
  # Buffer only validated identities and masked evidence until the page commits.
  class ViolationPage
    MAX_EVIDENCE_BYTES = 4096

    def initialize(check, config)
      @check = check
      @generation = config.fetch("identity_generation")
      @keys = RuleDefinition.identity_keys(config)
      @evidence = config.fetch("evidence_columns")
      @detections = {}
    end

    def add!(row)
      identity = row.slice(*@keys)
      fingerprint = Digest::SHA256.hexdigest(JSON.generate([
        @check.target_id, @check.rule_id, @generation, identity
      ]))
      @detections[fingerprint] = [ identity, masked_evidence(row) ]
    end

    def fingerprints = @detections.keys
    def exclude!(keys) = @detections.except!(*keys)

    # Called inside the checkpoint transaction with the rule and check locked.
    # Lock existing episodes against concurrent resolution or disposition.
    def persist!
      @detections.each_slice(250) do |batch|
        existing = Violation.unresolved.where(fingerprint: batch.map(&:first)).lock.index_by(&:fingerprint)
        now = Time.current
        occurrences = batch.map do |fingerprint, (identity, evidence)|
          episode = existing[fingerprint] || Violation.new(rule: @check.rule, target: @check.target,
            fingerprint: fingerprint, identity_generation: @generation, identity_values: JSON.generate(identity),
            first_detected_at: now, detection_count: 0)
          episode.update!(last_detected_at: now, detection_count: episode.detection_count + 1, current_evidence: evidence)
          { check_id: @check.id, violation_id: episode.id, fingerprint: fingerprint, detected_at: now, evidence: evidence }
        end
        Occurrence.insert_all!(occurrences)
      end
    end

    private

    def masked_evidence(row)
      evidence = {}
      @evidence.each do |name|
        evidence[name] = row.fetch(name).nil? ? nil : "[redacted]"
        if JSON.generate(evidence).bytesize > MAX_EVIDENCE_BYTES
          evidence.delete(name)
          break
        end
      end
      evidence
    end
  end
end
