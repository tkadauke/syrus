# Reads a pull request's reviews the way approval decisions need them.
#
# A reviewer's verdict is their latest decisive review: APPROVED,
# CHANGES_REQUESTED or DISMISSED (GitHub rewrites a dismissed review's state
# to DISMISSED). COMMENTED and PENDING reviews do not change a verdict.
#
# An approval stands while no reviewer's verdict is CHANGES_REQUESTED and at
# least one human reviewer's verdict is APPROVED. Bot reviews never count as
# approval -- that includes the repository App's own mirror of a Syrus-side
# approval -- but a bot requesting changes still withdraws one.
#
# Recording a `github_review` approval (PollPullRequestJob), keeping it
# (PollPullRequestJob withdraws it once it no longer stands) and honouring it
# at landing (AutoMergeGate) all read the same verdicts, so a recorded
# approval is never re-approved by one reader and withdrawn by another.
module GithubReviewApprovals
  WRITE_ASSOCIATIONS = %w[OWNER MEMBER COLLABORATOR].freeze
  DECISIVE_STATES = %w[APPROVED CHANGES_REQUESTED DISMISSED].freeze

  module_function

  # login (downcased) => that reviewer's latest decisive review. Reviews are
  # ordered by submitted_at, falling back to the order GitHub listed them in.
  def latest_decisive(reviews)
    Array(reviews)
      .each_with_index
      .select { |review, _| DECISIVE_STATES.include?(state(review)) && login(review).present? }
      .sort_by { |review, index| [ submitted_at(review)&.to_f || 0.0, index ] }
      .each_with_object({}) { |(review, _), latest| latest[login(review)] = review }
  end

  def changes_requested?(reviews)
    latest_decisive(reviews).values.any? { |review| state(review) == "CHANGES_REQUESTED" }
  end

  # Human reviewers whose verdict is APPROVED, or none at all while any
  # reviewer requests changes. `write_access:` keeps only reviewers with write
  # access to the repository; `commit_sha:` keeps only approvals of that exact
  # commit.
  def standing_approvals(reviews, write_access: true, commit_sha: nil)
    latest = latest_decisive(reviews).values
    return [] if latest.any? { |review| state(review) == "CHANGES_REQUESTED" }

    latest.select do |review|
      state(review) == "APPROVED" &&
        !bot?(review) &&
        (!write_access || WRITE_ASSOCIATIONS.include?(value(review, :author_association).to_s)) &&
        (commit_sha.nil? || value(review, :commit_id).to_s == commit_sha.to_s)
    end
  end

  def bot?(review)
    user = value(review, :user)
    value(user, :type).to_s.casecmp?("bot") || value(user, :login).to_s.downcase.end_with?("[bot]")
  end

  def state(review) = value(review, :state).to_s

  def login(review) = value(value(review, :user), :login).to_s.downcase

  def submitted_at(review)
    raw = value(review, :submitted_at)
    return raw.to_time if raw.respond_to?(:to_time) && !raw.is_a?(String)
    return if raw.blank?

    Time.zone.parse(raw.to_s)
  rescue ArgumentError
    nil
  end

  def value(resource, key)
    return if resource.nil?
    return resource.public_send(key) if resource.respond_to?(key)
    if resource.respond_to?(:key?) && resource.respond_to?(:[])
      return resource[key] if resource.key?(key)
      return resource[key.to_s] if resource.key?(key.to_s)
    end

    nil
  end
end
