module ConnectedAccounts
  class RefreshAccountsJob < Syrus::Host::BackgroundJob
    TRANSIENT_FAILURE_COOLDOWN = 1.hour

    queue_as :low_priority_maintenance
    retry_on Provider::TransientError, wait: :polynomially_longer, attempts: 5

    def perform(account_id = nil)
      return unless ConnectedAccounts.enabled?

      if account_id
        account = Account.connected.find_by(id: account_id)
        TokenMaintenance.call(account) if account
      else
        accounts_due_for_maintenance.find_each { |account| self.class.perform_later(account.id) }
      end
    end

    private

    def accounts_due_for_maintenance
      Account.connected.where(last_error_at: nil)
        .or(Account.connected.where(last_error_at: ..TRANSIENT_FAILURE_COOLDOWN.ago))
    end
  end
end
