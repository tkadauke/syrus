module Actions
  module Review
    class Feedback < Subject
      TYPE = "feedback"
      MODEL = PrReviewComment
      READ_ONLY = [].freeze
      KEYS = %w[apply ignore replace retry].freeze

      def self.picker_scope(jobs, key)
        jobs = jobs.where(state: %w[implemented failed]) unless key == "ignore"
        comments = scope(jobs)
        key == "retry" ? comments.where(handling_state: "failed").where.not(handling_workflow_id: nil) : comments
      end

      def self.scope(jobs)
        confirm = jobs.joins(:repository).where(repositories: { feedback_policy: "confirm" })
        super.pending_for_operator_review.where(job_id: confirm.select(:id))
          .or(super.retryable_handling_review).preload(:handling_workflow)
      end

      def self.revision(comment, job_revision)
        [ job_revision, comment.updated_at.iso8601(6), comment.handling_workflow_id ].join(":")
      end

      def revision = self.class.revision(record, job_revision)
      def lock_for_action! = record.lock!
      def label = "##{record.id} @#{record.github_handle} · #{record.body.to_s.squish}"

      def commands(keys = KEYS)
        return {} unless writable?
        pending = job.repository.feedback_policy_confirm? ? record.pending_for_operator? : record.retryable_handling?
        return {} unless pending
        return { "ignore" => true } if keys == [ "ignore" ]

        available = (job.implemented? || job.failed?) && !active_work? || blocked(:feedback)
        { "apply" => available, "replace" => available, "ignore" => true,
          "retry" => record.retryable_handling? && available }
      end

      def details(key = nil)
        previous = record.handling_workflow if key == "retry"
        super.merge(comment_id: record.id, body: previous&.artifact("chat_feedback").presence || record.body,
          workflow_id: record.handling_workflow_id, comments: previous&.artifact("pr_review_comment_ids"))
      end
    end
  end
end
