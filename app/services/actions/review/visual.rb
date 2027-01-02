module Actions
  module Review
    class Visual < PullRequest
      KEYS = %w[run_visual_review run_visual_diff].freeze

      def commands
        return {} unless writable? && visual_state? && !active_work? && ManualVisualReviewSubmission.visual_review_configured?(job)

        { "run_visual_review" => !job.landing?, "run_visual_diff" => VisualDiffSubmission.comparison_available?(job) }
      end
    end
  end
end
