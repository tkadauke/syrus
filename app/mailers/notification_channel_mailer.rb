# A notification sent to a user's mailbox because a caller chose the mail
# channel for it.
class NotificationChannelMailer < ApplicationMailer
  def notice(user, body, target_path)
    @body = body
    @url = target_path.present? ? "#{root_url.chomp('/')}#{target_path}" : nil
    mail to: user.email_address, subject: t(".subject", body: body.truncate(80))
  end
end
