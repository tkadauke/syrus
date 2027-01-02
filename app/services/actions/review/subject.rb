module Actions
  module Review
    class Subject
      attr_reader :user, :job, :record

      def initialize(user, record)
        @user = user
        @record = record
        @job = self.class.job_for(record)
      end

      def self.job_for(record) = record.job

      def self.scope(jobs)
        self::MODEL.where(job_id: jobs.select(:id)).includes(job: :repository)
      end

      def latest
        return @latest if defined?(@latest)

        @latest = job.workflows.reorder(id: :desc).first
      end

      def lock_for_action! = nil
      # Discovery must not reconcile terminal workflows as a side effect.
      def active_work? = job.any_active_run? || WorkUnits::Ownership.active_for_job?(job)
      def visual_state? = job.implemented? || job.approved? || job.landing?
      def writable? = JobPolicy.new(user, job).manage_execution?
      def repairs = @repairs ||= Repairs::Availability.new(job)
      def status(entry) = entry.available? || (entry.disabled? && entry.message)
      def blocked(key) = I18n.t("review_actions.#{key}")

      def job_revision
        @job_revision ||= Digest::SHA256.hexdigest(JSON.generate([
          job.entity_revision, latest&.id, latest&.entity_revision, job.head_sha, job.branch_name,
          job.pr_number, job.external_pr_number, job.pr_checks_sha, job.pr_checks_state, job.pr_checks_failing_names,
          job.pr_checks_base_sha, job.mergeability_head_sha, job.landing_queue_blocked_reason
        ]))
      end

      def identity
        { type: self.class::TYPE, id: record.id.to_s, revision: revision }
      end

      def choice
        identity.merge(label: "#{job.slug} · #{label}".truncate(256))
      end

      def details(_key = nil)
        { job_id: job.id, label: choice[:label], head: job.pr_checks_sha || job.mergeability_head_sha }
      end
    end
  end
end
