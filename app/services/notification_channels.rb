# Sends one notification out through the delivery channels a caller names, in
# addition to the in-app notification: "mail" to the recipient's address, and
# any linked messaging platform, by its platform key, through its
# platform_delivery adapter to the recipient's linked identity. A channel the
# recipient has no way to receive, or one that is not installed, is skipped, and
# a channel that fails never keeps the others from being tried.
module NotificationChannels
  MAIL = "mail".freeze

  # What a platform adapter is handed in place of a chat message: the text.
  Text = Struct.new(:text) do
    def extract_text_from_content = text
  end

  # Returns the channels the notification was handed to.
  def self.deliver(user:, body:, channels:, target_path: nil, authorization: nil)
    Array(channels).map(&:to_s).uniq.select do |channel|
      deliver_to(channel, user: user, body: body, target_path: target_path, authorization: authorization)
    rescue StandardError => e
      Rails.logger.warn("[NotificationChannels] #{channel} delivery for user #{user.id} failed: #{e.class}: #{e.message}")
      false
    end
  end

  def self.deliver_to(channel, user:, body:, target_path:, authorization:)
    return deliver_mail(user, body, target_path, authorization) if channel == MAIL
    return false unless PlatformDelivery::Registry.registered?(channel)

    identity = user.platform_identities.find_by(platform: channel)
    return false unless identity
    if authorization
      notification = user.notifications.find_by(id: authorization.fetch(:notification_id))
      return false unless notification&.deliverable_for?(authorization.fetch(:scope), channel: channel)
    end

    PlatformDelivery::Registry.for(channel).deliver(message: Text.new(body), platform_identity: identity)
    true
  end
  private_class_method :deliver_to

  def self.deliver_mail(user, body, target_path, authorization)
    return false if user.email_address.blank?

    NotificationChannelMailer.with(locale: user.locale, authorization: authorization).notice(user, body, target_path).deliver_later
    true
  end
  private_class_method :deliver_mail
end
