require "digest"

class NotificationService
  def self.create_for(
    user:,
    kind:,
    job: nil,
    repository: nil,
    actor: nil,
    pr_url: nil,
    body:,
    target_path: nil,
    dedupe_key: nil,
    chat_work_event_dedupe_key: nil,
    delivery_scope: {},
    channels: []
  )
    raise ArgumentError, "unknown notification kind: #{kind}" unless Notification::KINDS.include?(kind)
    return nil unless user&.id && User.exists?(user.id)

    publish_chat_work_event(
      user: user,
      kind: kind,
      job: job,
      repository: repository,
      actor: actor,
      pr_url: pr_url,
      body: body,
      dedupe_key: chat_work_event_dedupe_key
    )

    return nil unless user.notification_preference_for(kind)

    notification = persist_notification(
      scoped: delivery_scope.present?,
      user: user,
      kind: kind,
      job: job,
      repository: repository,
      pr_url: pr_url,
      body: body,
      target_path: target_path,
      dedupe_key: dedupe_key
    )
    return nil unless notification

    # A failed live broadcast leaves the durable notification in place.
    # Hand off independent transports first, before a retry hits deduplication.
    enqueue_mobile_push(notification, delivery_scope)
    if channels.present?
      NotificationChannels.deliver(user: user, body: body, channels: channels, target_path: target_path,
        authorization: delivery_scope.any? ? { notification_id: notification.id, scope: delivery_scope } : nil)
    end

    ActionCable.server.broadcast(
      AppUserChannel.broadcasting_for(user),
      {
        v: ApiVersion::CURRENT,
        type: "notification_created",
        unread_count: user.notifications.unread.count,
        payload: {
          unread_count: user.notifications.unread.count,
          notification: notification_payload(notification)
        }
      }
    )

    notification
  end

  # Push is best-effort: a queue hiccup must never fail the caller that
  # merely wanted to record a notification.
  def self.enqueue_mobile_push(notification, delivery_scope)
    return unless user_has_mobile_devices?(notification.user_id)

    MobilePushDeliveryJob.perform_later(notification.id, delivery_scope)
  rescue StandardError => e
    Rails.logger.warn("[notifications] mobile push enqueue failed: #{e.class}: #{e.message}")
  end

  def self.user_has_mobile_devices?(user_id)
    MobileDevice.active.exists?(user_id: user_id)
  end

  def self.notification_payload(notification)
    {
      id: notification.id,
      kind: notification.kind,
      body: notification.body,
      read_at: notification.read_at&.iso8601,
      pr_url: notification.pr_url,
      job_id: notification.job_id,
      job_title: notification.job&.title,
      target_path: notification.target_path,
      created_at: notification.created_at.iso8601
    }
  end

  # workflow-engine-v3 B2: chat work events are not a notification firehose.
  #
  # Every notification used to become a chat work event, which is why the
  # old admin Supervisor chat drowned: most notifications report that
  # something *went fine*, and a queue of those buries the rare one that
  # needs a decision.
  #
  # Failure/attention kinds always publish -- they always warrant judgment.
  # Success-completion kinds also publish now, but only wake a chat when the
  # evaluator (see ChatEventEvaluator) finds transcript evidence the operator
  # actually cares about that specific outcome; routine progress kinds that
  # are neither a failure nor a real completion (a feedback round queued, an
  # external reviewer left a comment, PR feedback addressed) stay out of the
  # event pipeline entirely -- they are still notifications, the user sees
  # them, they just do not wake a scoped chat.
  CHAT_WORK_EVENT_KINDS = %w[
    job_failed main_broken main_inconclusive upstream_pr_closed investigation_escalated
    job_implemented pr_merged epic_completed main_recovered
  ].freeze

  def self.chat_work_event_kind?(kind) = CHAT_WORK_EVENT_KINDS.include?(kind.to_s)
  private_class_method :chat_work_event_kind?

  def self.publish_chat_work_event(user:, kind:, job:, repository:, actor:, pr_url:, body:, dedupe_key:)
    return unless chat_work_event_kind?(kind)

    transition_id = deterministic_job_transition_id(kind, job)

    ChatWorkEvents.publish!(
      kind: kind,
      severity: severity_for(kind),
      subject: subject_for(kind, job),
      repository: repository || job&.repository,
      job: job,
      actor: actor || user,
      summary: body,
      details: { "notification_kind" => kind, "job_id" => job&.id, "pr_url" => pr_url }.compact,
      dedupe_key: dedupe_key || ("job-transition:#{transition_id}" if transition_id) ||
        default_dedupe_key(kind, job, repository, body),
      deterministic: transition_id.present?
    )
  end
  private_class_method :publish_chat_work_event

  def self.deterministic_job_transition_id(kind, job)
    return unless job && kind.to_s.in?(%w[job_failed job_implemented pr_merged])

    job.last_recorded_state_transition_id
  end
  private_class_method :deterministic_job_transition_id

  def self.subject_for(kind, job)
    return "#{job.slug}: #{kind.to_s.humanize}" if job

    kind.to_s.humanize
  end
  private_class_method :subject_for

  def self.severity_for(kind)
    case kind.to_s
    when "job_failed", "main_broken" then "critical"
    when "main_inconclusive", "upstream_pr_closed", "investigation_escalated" then "warning"
    else "info"
    end
  end
  private_class_method :severity_for

  def self.default_dedupe_key(kind, job, repository, body)
    if job
      "notification:#{kind}:job:#{job.id}:#{job.updated_at.to_i}"
    else
      repository_id = repository&.id || "none"
      "notification:#{kind}:repository:#{repository_id}:#{Digest::SHA256.hexdigest(body.to_s)[0, 16]}"
    end
  end
  private_class_method :default_dedupe_key

  def self.persist_notification(scoped:, **attributes)
    user, kind, repository, dedupe_key = attributes.values_at(:user, :kind, :repository, :dedupe_key)
    if scoped && dedupe_key.present?
      # A scoped event can still be readable through another repository on
      # retry. Serialize the check and insert by recipient across those grants.
      return Notification.transaction do
        next unless User.where(id: user.id).lock.pick(:id)
        next if Notification.where(user: user, kind: kind, dedupe_key: dedupe_key).lock.exists?

        create_notification!(**attributes)
      end
    end

    return if duplicate_notification?(user:, kind:, repository:, dedupe_key:)

    create_notification!(**attributes)
  end
  private_class_method :persist_notification

  def self.duplicate_notification?(user:, kind:, repository:, dedupe_key:)
    return false if dedupe_key.blank? || repository.blank?

    Notification.exists?(
      user: user,
      kind: kind,
      repository: repository,
      dedupe_key: dedupe_key
    )
  end
  private_class_method :duplicate_notification?

  def self.create_notification!(user:, kind:, job:, repository:, pr_url:, body:, dedupe_key:, target_path: nil)
    Notification.create!(
      user: user,
      kind: kind,
      job: job,
      repository: repository,
      pr_url: pr_url,
      body: body,
      target_path: target_path,
      dedupe_key: dedupe_key
    )
  rescue ActiveRecord::RecordNotUnique
    raise unless duplicate_notification?(user: user, kind: kind, repository: repository, dedupe_key: dedupe_key)

    nil
  end
  private_class_method :create_notification!
end
