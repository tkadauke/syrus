class ProviderCredentialRecovery
  def self.commit!(user:, provider:, provider_account:)
    new(user:, provider:, provider_account:).commit!
  end

  def initialize(user:, provider:, provider_account:)
    @user = user
    @provider = provider.to_s
    @provider_account = provider_account
  end

  def commit!
    generation = provider_account.credential_generation
    ProviderAccount.transaction do
      provider_account.update!(recovered_credential_generation: generation)
      ProviderAvailabilityEvidence.create!(
        user: user,
        provider: provider,
        account_id: provider_account.public_id,
        status: "available",
        source: "credential_recheck",
        observed_at: Time.current,
        credential_generation: generation,
        details: {}
      )
    end
    App::ProviderAvailability.broadcast_changed(user:, provider:, provider_account:)
  end

  private

  attr_reader :user, :provider, :provider_account
end
