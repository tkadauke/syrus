require "set"

class ChatLandingUnitOutcome
  EPIC_KIND = "epic_landed".freeze
  BUNDLE_KIND = "job_bundle_landed".freeze

  def self.publish!(merge_train:, integration_sha:, unresolved_members:)
    new(merge_train:, integration_sha:, unresolved_members:).publish!
  end

  def self.dedupe_key(merge_train_id:, integration_sha:)
    "landing-unit:merge-train:#{merge_train_id}:#{integration_sha}"
  end

  def self.complete?(merge_train:, integration_sha:)
    outcome = new(
      merge_train: merge_train,
      integration_sha: integration_sha,
      unresolved_members: merge_train.members.reject { |member| member.state == "merged" }
    )
    outcome.complete?
  end

  def initialize(merge_train:, integration_sha:, unresolved_members:)
    @merge_train = merge_train
    @integration_sha = integration_sha
    @unresolved_job_ids = Array(unresolved_members).map(&:job_id).compact.to_set
  end

  def publish!
    ChatWorkEvents.publish!(
      kind: merge_train.epic_backed? ? EPIC_KIND : BUNDLE_KIND,
      severity: unresolved_jobs.empty? ? "info" : "warning",
      subject: subject,
      repository: merge_train.repository,
      epic: merge_train.epic,
      jobs: member_jobs,
      summary: summary,
      details: details,
      dedupe_key: dedupe_key,
      deterministic: true
    )
  end

  def complete?
    recipient_ids = recipients.chat_sessions.ids
    return true if recipient_ids.empty?

    ChatScopedEvent.where(chat_session_id: recipient_ids, dedupe_key: dedupe_key).count == recipient_ids.size
  end

  private

  attr_reader :merge_train, :integration_sha, :unresolved_job_ids

  def members
    @members ||= merge_train.members.includes(:job).to_a
  end

  def member_jobs
    @member_jobs ||= members.map(&:job).compact
  end

  def recipients
    @recipients ||= ChatScopedEventRecipients.new(
      repository: merge_train.repository,
      epic: merge_train.epic,
      jobs: member_jobs
    )
  end

  def landed_jobs
    @landed_jobs ||= members.filter_map { |member| member.job if member.state == "merged" }
  end

  def unresolved_jobs
    @unresolved_jobs ||= member_jobs.select { |job| unresolved_job_ids.include?(job.id) }
  end

  def subject
    merge_train.epic_backed? ? "#{merge_train.epic.slug} landed" : "Job bundle ##{merge_train.id} landed"
  end

  def summary
    return "#{subject} at #{integration_sha}; #{landed_jobs.size} member Job(s) landed." if unresolved_jobs.empty?

    "#{subject} at #{integration_sha}; #{landed_jobs.size} member Job(s) landed and #{unresolved_jobs.size} remain unresolved."
  end

  def details
    {
      "landing_unit_type" => merge_train.epic_backed? ? "epic" : "job_bundle",
      "merge_train_id" => merge_train.id,
      "epic_id" => merge_train.epic_id,
      "epic_slug" => merge_train.epic&.slug,
      "integration_sha" => integration_sha,
      "landed_job_ids" => landed_jobs.map(&:id),
      "landed_job_slugs" => landed_jobs.map(&:slug),
      "unresolved_job_ids" => unresolved_jobs.map(&:id),
      "unresolved_job_slugs" => unresolved_jobs.map(&:slug)
    }.compact
  end

  def dedupe_key
    self.class.dedupe_key(merge_train_id: merge_train.id, integration_sha: integration_sha)
  end
end
