class Notification < ApplicationRecord
  include HasConfigurableRetention

  KINDS = %w[
    job_failed job_implemented pr_comment_addressed pr_merged epic_completed upstream_pr_closed
    main_broken main_inconclusive main_recovered external_pr_feedback investigation_escalated
    chat_mention approval_request agent_question_asked
    chat_feedback_pending incident_activity monitor_incident_opened monitor_teardown_failed monitor_investigation_escalated
  ].freeze

  belongs_to :user
  belongs_to :job, optional: true
  belongs_to :repository, optional: true

  validates :kind, presence: true, inclusion: { in: KINDS }
  validates :body, presence: true
  validates :dedupe_key, length: { maximum: 191 }, allow_nil: true

  configurable_retention setting_key: :notification_retention_days, unit: :days

  scope :unread, -> { where(read_at: nil) }
  scope :recent, -> { order(created_at: :desc) }
  scope :prunable, -> {
    cutoff = retention_cutoff
    cutoff ? where("created_at < ?", cutoff) : none
  }

  # Scoped senders pass the references used to authorize the message to
  # asynchronous transports. Missing or disabled providers fail closed.
  def deliverable_for?(scope, channel:)
    return true if scope.empty?
    return false unless user.notification_preference_for(kind)

    scope.all? do |slug, references|
      record = SlugRefs::Resolver.resolve(slug, user: user).record
      record.respond_to?(:notification_allowed?) && record.notification_allowed?(user, channel, references)
    end
  end

  # Stable across delivery and reconciliation so APNs and the native app can
  # replace status updates for one subject without disturbing other alerts.
  def mobile_grouping_identifier
    return "job-#{job_id}" if job_id
    chat_match = target_path.to_s.match(%r{\A/chats/(\d+)(?:[/?#]|\z)})
    return "chat-#{chat_match[1]}" if chat_match
    return "repository-#{repository_id}" if repository_id

    "syrus"
  end
end
