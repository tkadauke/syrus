class PlatformIdentityLinking
  TOKEN_TTL = 15.minutes
  Result = Data.define(:outcome) do
    def linked? = outcome == :linked
    def already_linked? = outcome == :already_linked
  end

  class << self
    def generate(user:, platform:)
      nonce = SecureRandom.hex(32)
      payload = { "user_id" => user.id, "platform" => platform, "nonce" => nonce }
      Rails.cache.write(cache_key(payload), true, expires_in: TOKEN_TTL)
      verifier.generate(payload, expires_in: TOKEN_TTL)
    end

    def consume(token:, platform:, external_id:, external_handle: nil)
      payload = verifier.verify(token)
      return result(:invalid) unless payload["platform"] == platform

      user = User.find(payload["user_id"])
      user.with_lock do
        return result(:invalid) unless Rails.cache.delete(cache_key(payload))

        identity = PlatformIdentity.find_or_initialize_by(platform: platform, external_id: external_id.to_s)
        if identity.persisted? && identity.user_id != user.id
          return result(:already_linked)
        end

        identity.assign_attributes(user: user, external_handle: external_handle, linked_at: Time.current)
        identity.save!
        result(:linked)
      end
    rescue ActiveSupport::MessageVerifier::InvalidSignature, ActiveRecord::RecordNotFound
      result(:invalid)
    rescue ActiveRecord::RecordNotUnique
      result(:already_linked)
    end

    private

    def verifier = Rails.application.message_verifier(:platform_linking)

    def result(outcome) = Result.new(outcome: outcome)

    def cache_key(payload)
      nonce = payload["nonce"].to_s
      "platform_identity_linking:#{Digest::SHA256.hexdigest(nonce)}"
    end
  end
end
