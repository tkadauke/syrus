# A named, revocable personal API token. Every token carries the full access
# of its owning user. The plaintext is stored deterministic-encrypted so that
# authentication can look a presented token up with a WHERE clause and so the
# desktop app can recover the token it provisioned.
class ApiToken < ApplicationRecord
  PREFIX = "syrus_".freeze
  DEFAULT_NAME = "Default".freeze
  LAST_USED_RESOLUTION = 1.hour

  belongs_to :user

  encrypts :token, deterministic: true

  validates :name, presence: true, length: { maximum: 100 }
  validates :token, presence: true, uniqueness: true

  scope :active, -> { where(revoked_at: nil) }
  scope :revoked, -> { where.not(revoked_at: nil) }

  def self.generate_plaintext = PREFIX + SecureRandom.urlsafe_base64(32)

  # The active token matching a presented plaintext, or nil.
  def self.authenticate(plaintext)
    return if plaintext.blank?

    active.includes(:user).find_by(token: plaintext)
  end

  def active? = revoked_at.nil?

  def revoke!
    update!(revoked_at: Time.current) if active?
  end

  # Throttled so authentication does not write on every request.
  def touch_last_used!
    return if last_used_at && last_used_at > LAST_USED_RESOLUTION.ago

    update_columns(last_used_at: Time.current)
  end
end
