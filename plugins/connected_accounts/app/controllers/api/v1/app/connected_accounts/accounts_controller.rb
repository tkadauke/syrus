module Api::V1::App::ConnectedAccounts
  class AccountsController < Api::V1::App::BaseController
    def index
      accounts = ::ConnectedAccounts::Account.where(owner_kind: "user", owner_user: Syrus::Host::Current.user).includes(:credential_store_credential).order(:provider, :display_label)
      last_used = ::CredentialStore::CredentialAccessEvent.where(
        credential_id: accounts.map(&:credential_store_credential_id), action: "lease", result: "allowed"
      ).group(:credential_id).maximum(:created_at)
      providers = ::ConnectedAccounts::ProviderRegistry.all.filter_map do |provider|
        next if provider.token_authorization?

        { key: provider.key, display_name: provider.display_name, scopes: provider.connect_scope_keys,
          supports_read_only: provider.supports_read_only, authorization_kind: provider.authorization_kind }
      rescue ActiveRecord::RecordNotFound
        nil
      end
      render json: {
        action_account: Syrus::Host::Current.user.id,
        accounts: accounts.map { |account| serialized(account, last_used[account.credential_store_credential_id]) },
        providers:,
        memory_stores: Syrus::Host::Memory.providers,
        selected_memory_store: Syrus::Host::Memory.selected_provider(user: Syrus::Host::Current.user)
      }
    end

    def select_memory_store
      return head :conflict if params.key?(:action_account) && params[:action_account] != Syrus::Host::Current.user.id

      provider = params.require(:memory_store).require(:provider).to_s
      available = Syrus::Host::Memory.providers.pluck(:key)
      unless available.include?(provider)
        return render_error("unknown_memory_store", I18n.t("connected_accounts.errors.unknown_memory_store"), status: :unprocessable_content)
      end

      Syrus::Host::Current.user.update!(memory_store_provider: provider)
      render json: { selected_memory_store: provider }
    end

    def update
      account = with_account("edit") do |record|
        read_only = ActiveModel::Type::Boolean.new.cast(params.require(:account).require(:read_only))
        ceiling = if read_only
          declaration = ::ConnectedAccounts::ProviderRegistry.fetch(record.provider)
          record.granted_scopes & declaration.read_only_scope_keys
        else
          record.granted_scopes
        end
        record.update!(read_only:, scope_ceiling: ceiling)
        record
      end
      render json: { account: serialized(account, account.last_used_at) }
    end

    rescue_from Syrus::Host::Actions::Stale, with: -> { head :conflict }

    def destroy
      if params.key?(:action_revision) || params.key?(:action_account)
        with_account("disconnect") { |record| ::ConnectedAccounts::Disconnector.call(account: record, user: Syrus::Host::Current.user) }
        return head :no_content
      end

      account = owned_account
      ::ConnectedAccounts::Disconnector.call(account: account, user: Current.user)
      render json: { account: serialized(account, account.last_used_at) }
    end

    def create_personal_token
      values = personal_token_params
      account = ::ConnectedAccounts::PersonalTokenBroker.connect!(provider: values.fetch(:provider),
        token: values.fetch(:token), label: values[:display_label], user: Syrus::Host::Current.user)
      render json: { account: serialized(account, nil) }, status: :created
    rescue ::ConnectedAccounts::PersonalTokenBroker::Error => error
      render_error("validation_failed", error.message, status: :unprocessable_content)
    end

    def rotate_personal_token
      account = with_account("rotatePersonal") do |record|
        ::ConnectedAccounts::PersonalTokenBroker.connect!(provider: record.provider,
          token: params.require(:account).require(:token), label: record.display_label,
          user: Syrus::Host::Current.user, account: record)
      end
      render json: { account: serialized(account, account.last_used_at) }
    rescue ::ConnectedAccounts::PersonalTokenBroker::Error => error
      render_error("validation_failed", error.message, status: :unprocessable_content)
    end

    private

    def with_account(key)
      unless params.key?(:action_revision) || params.key?(:action_account)
        record = owned_account
        return record.with_lock do
          raise Syrus::Host::Actions::Stale if record.status == "revoked"

          yield record
        end
      end

      provider = ::ConnectedAccounts::SettingsActions
      Syrus::Host::Actions.with_targets!(
        provider:, command: "connected_accounts.connections.#{key}", account: params[:action_account].to_i,
        targets: [ { type: "connection", id: params[:id], revision: params[:action_revision] } ],
        type: "connection", scope: ->(user) { ::ConnectedAccounts::Account.where(owner_kind: "user", owner_user: user) },
        eligible: ->(user, record) { provider.new(user).scope(key).exists?(record.id) }, revision: provider.method(:revision)
      ) { |_, records| yield records.first }
    end

    def owned_account = ::ConnectedAccounts::Account.find_by!(id: params[:id], owner_kind: "user", owner_user: Syrus::Host::Current.user)

    def personal_token_params = params.require(:account).permit(:provider, :token, :display_label)

    def serialized(account, last_used_at)
      {
        id: account.id, revision: ::ConnectedAccounts::SettingsActions.revision(account), provider: account.provider, display_label: account.display_label,
        status: account.status, granted_scopes: account.granted_scopes, read_only: account.read_only,
        acting_modes: account.acting_modes, last_used_at: last_used_at&.iso8601,
        last_success_at: account.last_success_at&.iso8601, last_error_at: account.last_error_at&.iso8601,
        last_error: account.last_error,
        authorization_kind: authorization_kind_for(account),
        reauthorize_url: "/api/v1/app/connected_accounts/connect/#{CGI.escape(account.provider)}?#{URI.encode_www_form(
          scopes: account.granted_scopes.join(","), read_only: account.read_only
        )}"
      }
    end

    def authorization_kind_for(account)
      ::ConnectedAccounts::ProviderRegistry.fetch(account.provider).authorization_kind
    rescue KeyError
      "unknown"
    end
  end
end
