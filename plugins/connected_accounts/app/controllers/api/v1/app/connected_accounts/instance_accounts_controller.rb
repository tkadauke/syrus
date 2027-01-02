module Api::V1::App::ConnectedAccounts
  class InstanceAccountsController < Api::V1::App::Admin::BaseController
    def index
      declarations = ::ConnectedAccounts::ProviderRegistry.all.select(&:token_authorization?)
      render json: {
        accounts: ::ConnectedAccounts::Account.where(owner_kind: "instance").order(:provider).map { |account| serialized(account) },
        providers: declarations.map { |item| { key: item.key, display_name: item.display_name } }
      }
    end

    def create
      if params[:create_only] && ::ConnectedAccounts::AccountActions.removable([ account_params.fetch(:provider) ]).exists?
        return head :conflict
      end
      account = ::ConnectedAccounts::TokenBroker.connect!(provider: account_params.fetch(:provider),
        token: account_params.fetch(:token), label: account_params[:display_label], admin: Current.user)
      render json: { account: serialized(account) }, status: :created
    rescue ::ConnectedAccounts::TokenBroker::Error => error
      render_error("validation_failed", error.message, status: :unprocessable_content)
    end

    def destroy
      account = ::ConnectedAccounts::Account.find_by!(id: params[:id], owner_kind: "instance")
      if params.key?(:revision) && (account.revoked? || account.updated_at.iso8601(6) != params[:revision] ||
          ::ConnectedAccounts::ProviderRegistry.all.none? { |item| item.token_authorization? && item.key == account.provider })
        return head :conflict
      end
      ::ConnectedAccounts::Disconnector.call(account:, user: Current.user)
      render json: { account: serialized(account) }
    end

    private

    def account_params = params.require(:account).permit(:provider, :token, :display_label)

    def serialized(account)
      { id: account.id, revision: account.updated_at.iso8601(6), provider: account.provider, display_label: account.display_label,
        status: account.status, last_used_at: account.last_used_at&.iso8601 }
    end
  end
end
