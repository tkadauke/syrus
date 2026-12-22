module PushProtection
  # Who may rewrite the rejected ref. Mutable Job-owned branches are repaired in
  # place; synthesized or shared refs (merge-train / integration / promotion /
  # hotfix history) are quarantined and routed back to the originating Job.
  class RefPolicy
    def self.for(ref:, job: nil)
      normalized = ref.to_s.start_with?("refs/") ? ref.to_s : "refs/heads/#{ref}"
      owned_ref = "refs/heads/#{job&.branch_name}"
      return MutableJobRef.new if job&.branch_name.present? && normalized == owned_ref

      SharedRef.new
    end

    class MutableJobRef < RefPolicy
      def repairable? = true
      def outcome = :repair
    end

    class SharedRef < RefPolicy
      def repairable? = false
      def outcome = :quarantine
    end
  end
end
