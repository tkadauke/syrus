module GithubPrPollHelpers
  extend ActiveSupport::Concern

  COMMENT_WATERMARK_OVERLAP = 5.minutes

  private

  # The timestamp is only an ingestion optimization. Durable comment IDs are
  # the exactly-once boundary, so always include unrecorded comments even when
  # GitHub reports them at or behind the current watermark.
  def comments_needing_ingestion(comments, cutoff:, recorded: nil, &comment_kind)
    return comments if cutoff.nil?

    recorded ||= PrReviewComment.where(job: @job).pluck(:comment_kind, :github_comment_id).to_set
    overlap_cutoff = cutoff - COMMENT_WATERMARK_OVERLAP
    comments.select do |comment|
      created_at = comment.created_at
      key = [ comment_kind.call(comment), comment.id ]
      created_at.nil? || created_at >= overlap_cutoff || !recorded.include?(key)
    end
  end

  # Octokit returns Sawyer::Resource objects; serialize to a plain
  # hash that round-trips through Workflow.artifacts (JSON column).
  def serialize_comment(c)
    {
      "id"         => c.id,
      "author"     => c.user&.login,
      "body"       => c.body,
      "path"       => (c.respond_to?(:path) ? c.path : nil),
      "line"       => (c.respond_to?(:line) ? c.line : nil),
      "diff_hunk"  => (c.respond_to?(:diff_hunk) ? c.diff_hunk : nil),
      "created_at" => c.created_at&.iso8601,
      "attributed_to" => PrCommentAttributor.call(github_handle: c.user&.login.to_s, job: @job)
    }
  end

  def reject_syrus_bot_comments(comments)
    comments.reject { |comment| syrus_bot_comment?(comment) }
  end

  def syrus_bot_comment?(comment)
    user = comment.respond_to?(:user) ? comment.user : nil
    login = github_resource_value(user, :login).to_s.strip.downcase
    type = github_resource_value(user, :type).to_s.strip.downcase
    app_slug = AppSetting.current.github_app_slug.to_s.strip.downcase
    return false if login.blank? || app_slug.blank?

    bot_login = "#{app_slug.delete_suffix("[bot]")}[bot]"
    login == bot_login || (type == "bot" && login == app_slug)
  end

  def review_submitted_at(review)
    value = review.respond_to?(:submitted_at) ? review.submitted_at : nil
    return value if value.respond_to?(:to_time) && !value.is_a?(String)
    return if value.blank?

    Time.zone.parse(value.to_s)
  rescue ArgumentError
    nil
  end

  # Same-repo head means we have push access via the operator's
  # github_token. Forks would need maintainer-edits opt-in and a
  # different push URL.
  def we_control_head?(pr)
    pr.head&.repo&.full_name == pr.base&.repo&.full_name
  end

  def github_resource_value(resource, key)
    return unless resource
    return resource.public_send(key) if resource.respond_to?(key)
    if resource.respond_to?(:[]) && resource.respond_to?(:key?)
      return resource[key] if resource.key?(key)
      return resource[key.to_s] if resource.key?(key.to_s)
    end

    nil
  end
end
