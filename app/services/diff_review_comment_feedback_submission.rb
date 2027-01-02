class DiffReviewCommentFeedbackSubmission
  class StaleSelection < StandardError; end

  ALLOWED_JOB_STATES = %w[implemented approved failed].freeze
  RETRYABLE_WORKFLOW_STATES = %w[failed cancelled].freeze

  Result = Data.define(:workflow, :comments, :error) do
    def success? = error.blank?
  end

  def self.call(job:, comment_ids:, actor:, diff_review_version: nil, action_revisions: nil)
    new(job:, comment_ids:, actor:, diff_review_version:, action_revisions:).call
  end

  def initialize(job:, comment_ids:, actor:, diff_review_version:, action_revisions: nil)
    @job = job
    @action_revisions = action_revisions
    @requested_ids = Array(comment_ids).map(&:to_s).sort if action_revisions
    @comment_ids = Array(comment_ids).filter_map { |id| id.to_s.presence&.to_i }.uniq
    @actor = actor
    @diff_review_version = diff_review_version
  end

  def call
    return submit(selected_comments) unless @action_revisions

    # Serialize with chat feedback and keep the confirmed rows locked through
    # workflow creation and the transition from draft to submitted.
    job.with_lock do
      comments = selected_comments
      raise StaleSelection unless confirmed_selection?(comments)

      submit(comments)
    end
  rescue ActiveRecord::RecordInvalid => e
    Result.new(workflow: nil, comments: [], error: e.record.errors.full_messages.to_sentence)
  end

  private

  def confirmed_selection?(comments)
    return false unless diff_review_version && actor && comments.any?
    return false unless @requested_ids == @action_revisions.keys.sort && comments.size == @requested_ids.size

    comments.all? do |comment|
      comment.user_id == actor.id && @action_revisions[comment.id.to_s] == comment.updated_at.iso8601(6)
    end
  end

  def submit(comments)
    return Result.new(workflow: nil, comments: [], error: "Select at least one diff comment to submit.") if comment_ids.empty?
    return Result.new(workflow: nil, comments: [], error: "No pending or retryable diff comments were selected.") if comments.empty?

    result = ChatFeedbackSubmission.call(
      job: job,
      feedback: feedback_body(comments),
      allowed_states: ALLOWED_JOB_STATES,
      extra_artifacts: {
        "feedback_source" => feedback_source(comments),
        "diff_comments" => comments.map { |comment| structured_comment(comment) }
      }
    )
    return Result.new(workflow: nil, comments: comments, error: result.error) unless result.success?

    comments.each { |comment| mark_submitted!(comment, result.workflow) }

    Result.new(workflow: result.workflow, comments: comments, error: nil)
  end

  attr_reader :job, :comment_ids, :actor, :diff_review_version

  def selected_comments
    job.diff_review_comments
       .includes(:user, :workflow, :diff_review_version)
       .where(id: comment_ids)
       .for_diff_review_version(diff_review_version&.id)
       .lock(!@action_revisions.nil?)
       .ordered
       .select { |comment| submittable_comment?(comment) }
       .to_a
  end

  def submittable_comment?(comment)
    return true if comment.state == "draft"
    return false unless comment.state == "submitted"

    RETRYABLE_WORKFLOW_STATES.include?(comment.workflow&.state)
  end

  def feedback_body(comments)
    header = "Please address these #{comments.size} diff review #{'comment'.pluralize(comments.size)}."
    ([ header ] + comments.map { |comment| readable_comment(comment) }).join("\n\n")
  end

  def readable_comment(comment)
    prefix = review_note_origin?(comment) ? "[Review Note] " : ""
    return whole_review_comment(comment) unless comment.line_anchor?

    <<~COMMENT.strip
      - #{prefix}#{comment.path}:#{display_line(comment)} (#{comment.side})
        #{comment.body}
    COMMENT
  end

  def whole_review_comment(comment)
    prefix = review_note_origin?(comment) ? "[Review Note] " : ""
    <<~COMMENT.strip
      - #{prefix}Whole-review comment
        #{comment.body}
    COMMENT
  end

  def display_line(comment)
    comment.side == "left" ? comment.old_line : comment.new_line
  end

  def feedback_source(comments)
    {
      "kind" => "diff_review_comments",
      "diff_review_comment_ids" => comments.map(&:id),
      "diff_review_version_ids" => comments.map(&:diff_review_version_id).uniq,
      "confirmed_by" => "operator",
      "submitted_by_user_id" => actor&.id
    }
  end

  def structured_comment(comment)
    artifact = {
      "id" => comment.id,
      "diff_review_version" => structured_version(comment.diff_review_version),
      "anchor_kind" => comment.anchor_kind,
      "path" => comment.path,
      "side" => comment.side,
      "old_line" => comment.old_line,
      "new_line" => comment.new_line,
      "line" => comment.line_anchor? ? display_line(comment) : nil,
      "base_ref" => comment.base_ref,
      "head_ref" => comment.head_ref,
      "diff_hunk" => comment.diff_hunk,
      "context" => comment.context || {},
      "body" => comment.body,
      "author" => comment.user&.display_name || comment.user&.email_address,
      "created_at" => comment.created_at&.iso8601
    }
    artifact["review_note"] = structured_review_note(comment) if review_note_origin?(comment)
    artifact
  end

  def review_note_origin?(comment)
    comment.context.to_h["source"] == "review_note"
  end

  def structured_review_note(comment)
    return nil unless review_note_origin?(comment)

    context = comment.context.to_h
    metadata = context["review_note"].is_a?(Hash) ? context["review_note"] : {}
    {
      "id" => context["review_note_id"],
      "title" => context["review_note_title"],
      "summary" => context["review_note_summary"],
      "explanation" => context["review_note_explanation"],
      "reason_codes" => context["review_note_reason_codes"],
      "priority" => context["review_note_priority"],
      "confidence" => context["review_note_confidence"],
      "range" => context["review_note_range"] || metadata["range"]
    }.compact
  end

  def structured_version(version)
    return nil unless version

    {
      "id" => version.id,
      "version_index" => version.version_index,
      "base_sha" => version.base_sha,
      "head_sha" => version.head_sha,
      "base_ref" => version.base_ref,
      "head_ref" => version.head_ref,
      "trigger_kind" => version.trigger_kind,
      "label" => version.label,
      "reason" => version.reason
    }
  end

  def mark_submitted!(comment, workflow)
    comment.update!(state: "submitted", workflow: workflow, submitted_at: Time.current)
  end
end
