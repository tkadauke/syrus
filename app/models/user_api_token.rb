# Desktop provisioning needs to recover Default, which stays encrypted on User.
# Additional tokens only need an indexed digest for bearer authentication.
class UserApiToken < ApplicationRecord
  belongs_to :user

  validates :name, presence: true, length: { maximum: 100 },
    uniqueness: { scope: :user_id, case_sensitive: false },
    format: { without: /\Adefault\z/i }
  validates :token_digest, presence: true

  def issue!
    secret = User::API_TOKEN_PREFIX + SecureRandom.urlsafe_base64(32)
    update!(token_digest: Digest::SHA256.hexdigest(secret))
    secret
  end

  def self.matching(secret)
    where(token_digest: Digest::SHA256.hexdigest(secret))
  end
end
