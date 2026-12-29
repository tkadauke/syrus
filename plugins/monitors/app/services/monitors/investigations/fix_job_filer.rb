module Monitors
  module Investigations
    # Files the fix Job an investigation proposed, on the repository linked to
    # the failure's target. An operator's accept and the alert policy's
    # automatic filing both come here, so a fix Job is filed one way. The Job is
    # an ordinary implementation Job: only the investigation is a Job about the
    # monitor, and the monitor runs themselves never create one.
    class FixJobFiler
      # The value is the filed Job; a refusal is typed.
      def call(investigation, actor: nil)
        proposal = investigation.proposal
        return Result.refused(Refusal.new(:proposal_missing)) unless proposal.is_a?(Hash) && proposal["kind"] == "fix_job"

        repository = investigation.incident.monitor.target.repository
        return Result.refused(Refusal.new(:target_repository_unlinked, target_id: investigation.incident.monitor.target_id)) unless repository

        owner = actor || repository.user
        return Result.refused(Refusal.new(:fix_job_not_filed)) unless owner

        filed = Syrus::Host::DirectJobCreator.new(user: owner).call(
          repository: repository, title: proposal["title"], prompt_text: description(investigation, proposal)
        )
        filed.success? ? Result.ok(filed.job) : Result.refused(Refusal.new(:fix_job_not_filed))
      end

      private

      def description(investigation, proposal)
        incident = investigation.incident
        <<~TEXT.strip
          #{proposal['description']}

          ---
          Filed from the investigation of the confirmed failure of monitor "#{incident.monitor.name}" at step #{incident.step_id} (#{incident.outcome_code}), verdict #{investigation.verdict}.
        TEXT
      end
    end
  end
end
