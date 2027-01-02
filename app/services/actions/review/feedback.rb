module Actions
  module Review
    class Feedback < Subject
      TYPE = "feedback"
      MODEL = PrReviewComment
      GROUPS = %i[handling_state].freeze
      KEYS = %w[apply ignore replace retry].freeze
      def self.scope(jobs)
        super.actionable_comments.not_job_owner_comments.where(ignored_at: nil, handled_at: nil,
          handling_state: [ nil, "pending", "failed" ])
      end

      def self.revision(comment, job_revision)
        [ job_revision, comment.updated_at.iso8601(6), comment.handling_workflow_id ].join(":")
      end

      def revision = self.class.revision(record, job_revision)
      def lock_for_action! = record.lock!
      def label = "##{record.id} @#{record.github_handle} · #{record.body.to_s.squish}"

      def commands
        return {} unless writable?

        scope = job.repository.feedback_policy_confirm? ? job.pr_review_comments.pending_for_operator_review :
          job.pr_review_comments.retryable_handling_review
        return {} unless scope.exists?(id: record.id)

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
