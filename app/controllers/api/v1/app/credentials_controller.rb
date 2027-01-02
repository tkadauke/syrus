module Api
  module V1
    module App
      class CredentialsController < BaseController
        include ProviderAccountSerialization
        include ProviderRoutingRuleSerialization

        # Classic PATs expose OAuth scopes in response headers. Fine-grained
        # PATs are repository-permission based instead, so they return no
        # classic OAuth scopes here; CredentialProbe accepts that shape with an
        # explicit fine-grained-permissions message instead of calling it a
        # broadly valid token.
        GITHUB_REQUIRED_SCOPES = %w[ repo ].freeze

        def show
          render json: credentials_payload(Current.user)
        end

        def options
          # Options embed provider-account names (routing candidate selectors), so
          # the ETag must track account changes and clients must revalidate.
          accounts = Current.user.provider_accounts
          return unless stale?(etag: [ "credentials-options", Current.user.cache_key_with_version,
                                       accounts.count, accounts.maximum(:updated_at)&.utc&.iso8601(6) ])

          render json: { options: credentials_options(Current.user) }
        end

        def update
          attrs = credentials_params.to_h.reject { |key, value| blank_write_only_value?(key, value) }
          handle_submitted = attrs.key?("handle")
          requested_handle = attrs.delete("handle")

          if update_user_and_handle(attrs, requested_handle, handle_submitted: handle_submitted)
            refresh_affected_provider_availability(Current.user.saved_changes.keys)
            render json: credential_state_payload(Current.user.reload).merge(message: I18n.t("api.credentials.updated"))
          else
            render_error("validation_failed", Current.user.errors.full_messages.to_sentence,
                         status: :unprocessable_content)
          end
        end

        rescue_from Syrus::Host::Actions::Stale, with: -> { head :conflict }

        def clear_credential
          credential = params[:credential].to_s
          unless User::CLEARABLE_CREDENTIALS.key?(credential)
            render_error("unknown_credential", I18n.t("api.credentials.unknown"), status: :unprocessable_content)
            return
          end

          if params.key?(:action_account) || params.key?(:action_revision)
            ::Actions::Providers::Account.clear!(params[:action_account], credential, params[:action_revision])
          else
            Current.user.clear_credential!(credential)
          end
          refresh_affected_provider_availability([ credential ])
          render json: credential_state_payload(Current.user.reload).merge(
            message: I18n.t("api.credentials.cleared", label: credential_label(credential))
          )
        end

        def test_credential
          credential = params[:credential].to_s
          unless testable_credentials.include?(credential)
            render_error("unknown_credential", I18n.t("api.credentials.unknown"), status: :unprocessable_content)
            return
          end

          result = CredentialProbe.call(user: Current.user, credential: credential)
          render json: {
            credential_test: result.as_json,
            message: result.message
          }
        end

        # Validate a pasted-but-unsaved GitHub token (onboarding modal). Probes
        # GitHub and reports whether the token authenticates and carries the
        # scopes Syrus needs before the operator commits it.
        def test_github_token
          result = CredentialProbe.github_token(
            token: params[:github_token].to_s,
            required_scopes: GITHUB_REQUIRED_SCOPES,
            probe_repository: params[:probe_repository].to_s
          )
          render json: {
            credential_test: result.as_json,
            message: result.message
          }
        end

        # Validate a pasted-but-unsaved Gemini API key (the video-walkthrough
        # setup sheet), through whichever plugin registered that credential's
        # probe. 404s when nothing did -- the key belongs to a plugin that is
        # not installed or not enabled, so there is nothing to validate against.
        def test_gemini_key
          probe = if params.key?(:action_account)
            return head :conflict unless params[:action_account].to_s == Current.user.id.to_s && !Current.delegated_repository_ids

            ::Actions::Providers::Account.new(Current.user).gemini_probe
          else
            CredentialProbe.key_probe_for("gemini_api_key")
          end
          return render_error("credential_probe_unavailable", I18n.t("api.credentials.gemini_probe_unavailable"), status: :not_found) unless probe

          result = probe.key(key: params[:gemini_api_key].to_s)
          render json: {
            credential_test: result.as_json,
            message: result.message
          }
        end

        # Preflight: does `claude --print` already work on this machine using
        # the operator's local Claude login? Lets the wizard skip token setup
        # for bare-metal subscribers.
        def test_claude_cli
          result = CredentialProbe.claude_cli_ready(user: Current.user)
          render json: { credential_test: result.as_json, message: result.message }
        end

        # Start the Claude subscription OAuth flow. Generates PKCE material,
        # stashes it in the session, and returns the authorize URL the modal
        # opens. Uses the provider-hosted paste callback (the only redirect the
        # client whitelists), so the authorize page shows a code to copy back.
        def claude_oauth_start
          oauth = claude_oauth!
          flow = oauth.begin(redirect_uri: oauth.const_get(:PASTE_REDIRECT_URI))
          session[:claude_oauth] = {
            "verifier" => flow.verifier,
            "state" => flow.state,
            "redirect_uri" => flow.redirect_uri,
            "provider_account" => ActiveModel::Type::Boolean.new.cast(params[:provider_account]),
            "provider_account_id" => params[:provider_account_id].presence,
            "label" => params[:label].presence
          }
          render json: { authorize_url: flow.authorize_url }
        end

        # Finish the Claude OAuth flow: exchange the pasted code (raw or the
        # `code#state` form the provider shows) for a long-lived token, save it,
        # and test it. Requires a prior claude_oauth_start in this session.
        #
        # If the pasted value is already a long-lived token (sk-ant-* prefix,
        # as generated by `claude setup-token`), it is saved directly without
        # an OAuth exchange and the session PKCE stash is cleared regardless.
        def claude_oauth_exchange
          pasted = params[:code].to_s
          oauth = claude_oauth!

          if oauth.looks_like_token?(pasted)
            if provider_account_oauth_requested?(params)
              account = save_oauth_provider_account!(
                provider_key: "claude",
                authentication_kind: "claude_oauth_token",
                credential_payload: { "claude_oauth_token" => pasted.strip },
                target: params
              )
              session.delete(:claude_oauth)
              return render_oauth_provider_account(account)
            end
            Current.user.update!(claude_oauth_token: pasted.strip)
            refresh_affected_provider_availability(Current.user.saved_changes.keys)
            session.delete(:claude_oauth)
            probe = CredentialProbe.call(user: Current.user, credential: "claude_oauth_token")
            return render json: { credential_test: probe.as_json, message: probe.message }
          end

          stash = session[:claude_oauth].to_h
          if stash["verifier"].blank?
            message = I18n.t("api.credentials.claude_oauth_not_started")
            log_oauth_exchange_failure(provider: "claude", response: "oauth_not_started", reason: "not_started", message: message)
            render_error("oauth_not_started", message, status: :unprocessable_content)
            return
          end

          token, identity_email = oauth.exchange_with_identity(
            code: pasted,
            verifier: stash["verifier"],
            state: stash["state"],
            redirect_uri: stash["redirect_uri"]
          )
          if provider_account_oauth_requested?(stash)
            account = save_oauth_provider_account!(
              provider_key: "claude",
              authentication_kind: "claude_oauth_token",
              credential_payload: { "claude_oauth_token" => token },
              target: stash,
              identity_email: identity_email
            )
            session.delete(:claude_oauth)
            return render_oauth_provider_account(account)
          end
          Current.user.update!(claude_oauth_token: token)
          refresh_affected_provider_availability(Current.user.saved_changes.keys)
          session.delete(:claude_oauth)

          probe = CredentialProbe.call(user: Current.user, credential: "claude_oauth_token")
          render json: { credential_test: probe.as_json, message: probe.message }
        rescue StandardError => e
          raise unless oauth_exchange_error?(e)

          log_oauth_exchange_failure(provider: "claude", response: "oauth_exchange_failed", reason: e.try(:reason) || "upstream_rejected", message: e.message)
          render_error("oauth_exchange_failed", I18n.t("api.credentials.oauth_exchange_failed", error: e.message), status: :unprocessable_content)
        end

        def codex_oauth_start
          oauth = codex_oauth!
          flow = oauth.begin(redirect_uri: oauth.const_get(:PASTE_REDIRECT_URI))
          session[:codex_oauth] = {
            "verifier" => flow.verifier,
            "state" => flow.state,
            "redirect_uri" => flow.redirect_uri,
            "provider_account" => ActiveModel::Type::Boolean.new.cast(params[:provider_account]),
            "provider_account_id" => params[:provider_account_id].presence,
            "label" => params[:label].presence
          }
          listener_started = oauth.start_callback_listener(user: Current.user)
          render json: { authorize_url: flow.authorize_url, listener_started: listener_started }
        end

        def codex_oauth_exchange
          oauth = codex_oauth!
          stash = session[:codex_oauth].to_h
          if stash["verifier"].blank?
            message = I18n.t("api.credentials.chatgpt_oauth_not_started")
            log_oauth_exchange_failure(provider: "codex", response: "oauth_not_started", reason: "not_started", message: message)
            render_error("oauth_not_started", message, status: :unprocessable_content)
            return
          end

          auth_json = oauth.exchange(
            code: params[:code].to_s,
            verifier: stash["verifier"],
            state: stash["state"],
            redirect_uri: stash["redirect_uri"]
          )
          if provider_account_oauth_requested?(stash)
            account = save_oauth_provider_account!(
              provider_key: "codex",
              authentication_kind: "chatgpt_login",
              credential_payload: { "codex_auth_mode" => "chatgpt_login", "codex_auth_json" => auth_json },
              target: stash
            )
            session.delete(:codex_oauth)
            return render_oauth_provider_account(account)
          end
          Current.user.update!(codex_auth_mode: "chatgpt_login", codex_auth_json: auth_json)
          session.delete(:codex_oauth)

          probe = CredentialProbe.call(user: Current.user, credential: "codex_auth_json")
          commit_provider_recovery!("codex", Current.user.default_provider_account("codex")) if probe.ok
          render json: { credential_test: probe.as_json, message: probe.message }
        rescue StandardError => e
          raise unless oauth_exchange_error?(e)

          log_oauth_exchange_failure(provider: "codex", response: "oauth_exchange_failed", reason: e.try(:reason) || "upstream_rejected", message: e.message)
          render_error("oauth_exchange_failed", I18n.t("api.credentials.oauth_exchange_failed", error: e.message), status: :unprocessable_content)
        end

        def create_api_token
          name = params[:name].is_a?(String) ? params[:name].strip : ""
          secret = Current.user.with_lock do
            if name.casecmp?("Default") && Current.user.api_token.blank?
              Current.user.generate_api_token!
            else
              Current.user.user_api_tokens.build(name: name).issue!
            end
          end
          render json: credential_state_payload(Current.user.reload).merge(
            message: I18n.t("api.credentials.api_token_created"), new_api_token: secret
          ), status: :created
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
          render_error("invalid_token_name", I18n.t("api.credentials.invalid_token_name"), status: :unprocessable_content)
        end

        def rotate_api_token
          id = request.path_parameters[:id]
          new_token = Current.user.with_lock do
            id ? Current.user.user_api_tokens.find(id).issue! : Current.user.generate_api_token!
          end
          render json: credential_state_payload(Current.user.reload).merge(
            message: I18n.t("api.credentials.api_token_rotated"),
            new_api_token: new_token
          )
        end

        def revoke_api_token
          id = request.path_parameters[:id]
          Current.user.with_lock do
            id ? Current.user.user_api_tokens.find(id).destroy! : Current.user.revoke_api_token!
          end
          render json: credential_state_payload(Current.user.reload).merge(message: I18n.t("api.credentials.api_token_revoked"))
        end

        # Onboarding-only: auto-enables the exact plugin backing the agent
        # provider the Configure Agent modal just connected. Never available
        # to non-admins or once the operator has finished first-run setup, and
        # never able to enable anything other than the plugin
        # OnboardingAgentProviderPlugin resolves for the given provider key.
        def connect_onboarding_provider
          unless Current.user.admin? && onboarding_in_progress?
            render_error("forbidden", I18n.t("api.credentials.onboarding_only"), status: :forbidden)
            return
          end

          provider = params[:provider].to_s
          plugin = ::App::OnboardingAgentProviderPlugin.connect!(provider, user: Current.user)
          unless plugin
            render_error("unknown_provider", I18n.t("api.credentials.provider_plugin_not_found", provider: provider.inspect),
                         status: :unprocessable_content)
            return
          end

          render json: credential_state_payload(Current.user.reload).merge(message: I18n.t("api.credentials.provider_enabled", provider: plugin.display_name || plugin.name))
        rescue ::Admin::PluginEnabler::ExperimentalPluginsBlocked => e
          render_error("beta_mode_not_enabled", I18n.t("api.credentials.provider_enable_failed", error: e.message), status: :unprocessable_content)
        end

        def recheck_provider_availability
          provider = provider_param
          return unless provider

          result = refresh_provider_availability(provider)
          ProviderAvailabilityWakeup.call(provider: provider, user: Current.user)
          render json: {
            provider: provider,
            availability: ::App::ProviderAvailability.for_user(Current.user.reload, provider, cached: false, resolve_default_account: false),
            message: result&.message.presence || I18n.t("api.credentials.availability_rechecked", provider: provider.titleize)
          }
        end

        def override_provider_availability
          provider = provider_param
          return unless provider

          Current.user.override_provider_availability!(provider, by_user: Current.user)
          ProviderAvailabilityWakeup.call(provider: provider, user: Current.user)
          user = Current.user.reload
          render json: {
            user: user_json(user),
            provider: provider,
            availability: ::App::ProviderAvailability.for_user(user, provider, cached: false),
            message: I18n.t("api.credentials.availability_override_enabled", provider: provider.titleize)
          }
        end

        private

        def provider_account_oauth_requested?(target)
          target[:provider_account_id].present? || target["provider_account_id"].present? ||
            target[:label].present? || target["label"].present? ||
            ActiveModel::Type::Boolean.new.cast(target[:provider_account] || target["provider_account"])
        end

        def save_oauth_provider_account!(provider_key:, authentication_kind:, credential_payload:, target:, identity_email: nil)
          public_id = target[:provider_account_id].presence || target["provider_account_id"].presence
          account = if public_id
            Current.user.provider_accounts.find_by!(public_id: public_id, provider_key: provider_key)
          else
            position = (Current.user.provider_accounts.where(provider_key: provider_key).maximum(:position) || -1) + 1
            Current.user.provider_accounts.build(provider_key: provider_key, position: position)
          end
          if account.new_record?
            account.label = target[:label].presence || target["label"].presence
            account.identity_email = identity_email
          end
          account.authentication_kind = authentication_kind
          account.credential_payload = credential_payload
          account.save!
          account
        end

        def render_oauth_provider_account(account)
          result = AgentProviders.for(account.provider_key).refresh_usage!(user: Current.user, provider_account: account, force: true)
          availability = ::App::ProviderAvailability.for_user(Current.user, account.provider_key, provider_account: account, cached: false)
          validated = result.respond_to?(:ok?) && result.ok?
          if validated
            commit_provider_recovery!(account.provider_key, account)
            availability = ::App::ProviderAvailability.for_user(Current.user, account.provider_key, provider_account: account, cached: false)
          end
          credential_ok = result.respond_to?(:ok?) ? result.ok? : availability&.dig(:state) != "auth_error"
          render json: {
            provider_account: provider_account_json(account, availability: availability),
            credential_test: { credential: account.authentication_kind, ok: credential_ok, message: result.try(:message) || availability&.dig(:message), details: {} },
            message: result.try(:message) || availability&.dig(:message)
          }
        end

        def credentials_payload(user)
          credential_state_payload(user).merge(
            credential_actions: ::Actions::Providers::Account.new(user).credential_actions,
            github_rate_limit: github_rate_limit_json(user),
            provider_availability: ::App::ProviderAvailability.all_for_user(user),
            sign_in_identities: user.sign_in_identities.order(:provider).as_json(only: %i[id provider subject email name groups created_at updated_at])
          )
        end

        def credential_state_payload(user)
          {
            user: user_json(user),
            credential_status: credential_status_json(user),
            provider_accounts: provider_accounts_json(user.provider_accounts.in_position_order)
          }
        end

        def documents_payload(user)
          result = PersonalDocuments::Query.new(user:, params:).call
          chat_ids = result.documents.filter_map do |document|
            source_url = document.source_url.to_s
            match = PersonalDocuments::Origin::CHAT_UPLOAD_PATTERN.match(source_url) ||
                    PersonalDocuments::Origin::CHAT_CAPTURE_PATTERN.match(source_url)
            match && match[:chat_id].to_i
          end
          chats_by_id = user.chat_sessions.where(id: chat_ids).index_by(&:id)
          {
            documents: result.documents.map { |document| document_json(document, chats_by_id:) },
            pagination: {
              page: result.page,
              per_page: result.per_page,
              total: result.total,
              total_pages: result.total_pages,
              first_item: result.total.zero? ? 0 : ((result.page - 1) * result.per_page) + 1,
              last_item: [ result.page * result.per_page, result.total ].min
            }
          }
        end

        def user_json(user)
          {
            id: user.id,
            email_address: user.email_address,
            name: user.name,
            first_name: user.first_name,
            last_name: user.last_name,
            profile_location: user.profile_location,
            profile_company: user.profile_company,
            profile_website: user.profile_website,
            display_name: user.display_name,
            handle: user.handle,
            github_handle: user.github_handle,
            profile_bio: user.profile_bio,
            avatar_url: user.avatar_url,
            admin: user.admin?,
            role: user.role,
            agent_provider: user.agent_provider,
            chat_provider: user.chat_provider,
            codex_auth_mode: user.codex_auth_mode,
            agent_max_turns: user.agent_max_turns,
            recent_chats_group_size: user.recent_chats_group_size,
            provider_availability_pause_thresholds: User.agent_providers.to_h do |provider|
              [ provider, user.provider_availability_pause_threshold_for(provider) ]
            end,
            provider_availability_overrides: user.provider_availability_overrides.to_h,
            scheduling_paused: user.scheduling_paused,
            mobile_chat_auto_hide_header: user.mobile_chat_auto_hide_header?,
            question_eagerness: user.question_eagerness,
            question_answer_timeout_seconds: user.question_answer_timeout_seconds,
            auto_approve_mode: user.auto_approve_mode,
            locale: user.locale
          }
        end

        def credential_status_json(user)
          tokens = user.api_token_summaries
          {
            github_token: user.github_token.present?,
            claude_oauth_token: user.claude_oauth_token.present?,
            codex_api_key: user.codex_api_key.present?,
            codex_auth_json: user.codex_auth_json.present?,
            gemini_api_key: user.gemini_api_key.present?,
            muse_api_key: user.muse_api_key.present?,
            api_token: tokens.any?,
            api_tokens: tokens
          }
        end

        def github_rate_limit_json(user)
          return nil unless user.gh_rate_limit_observed_at

          {
            remaining: user.gh_rate_limit_remaining,
            limit: user.gh_rate_limit_limit,
            resource: user.gh_rate_limit_resource || "core",
            reset_at: user.gh_rate_limit_reset_at&.iso8601,
            observed_at: user.gh_rate_limit_observed_at&.iso8601
          }
        end

        def document_json(document, chats_by_id: {})
          {
            id: document.id,
            kind: document.kind,
            filename: document.filename,
            content_type: document.content_type,
            byte_size: document.byte_size,
            source_url: document.source_url,
            created_at: document.created_at.iso8601,
            updated_at: document.updated_at.iso8601,
            origin: PersonalDocuments::Origin.for(document, chats_by_id:).as_json,
            file_path: document.file.attached? ? "/api/v1/app/credentials/documents/#{document.id}/file" : nil
          }
        end

        def credentials_options(user)
          {
            locales: User::LOCALES,
            agent_providers: User.agent_providers,
            agent_provider_labels: User.agent_providers.to_h do |provider|
              [ provider, ::App::Presentation.agent_provider_label(provider) ]
            end,
            provider_account_credential_attributes: User.agent_providers.to_h do |provider|
              [ provider, AgentProviders.for(provider).credential_attributes.map(&:to_s) ]
            end,
            chat_providers: User.chat_providers.select { |provider| user.chat_provider_configured?(provider) },
            chat_provider_labels: User.chat_providers.to_h do |provider|
              [ provider, ChatProviders.display_name(provider) ]
            end,
            roles: User::ROLES,
            codex_auth_modes: User::CODEX_AUTH_MODES,
            agent_max_turns: {
              min: User::AGENT_MAX_TURNS_RANGE.first,
              max: User::AGENT_MAX_TURNS_RANGE.last
            },
            recent_chats_group_size: {
              min: User::RECENT_CHATS_GROUP_SIZE_RANGE.first,
              max: User::RECENT_CHATS_GROUP_SIZE_RANGE.last
            },
            clearable_credentials: User::CLEARABLE_CREDENTIALS.keys.map do |value|
              { value: value, label: credential_label(value) }
            end,
            auto_approve_modes: AutoApproveModes.options
          }.merge(provider_routing_options: provider_routing_options_json(user))
        end

        def testable_credentials
          %w[ github_token claude_oauth_token codex_api_key codex_auth_json gemini_api_key muse_api_key agy ].select do |credential|
            CredentialProbe.probe_handler_for(credential)
          end
        end

        def credential_label(credential)
          I18n.t("api.credentials.labels.#{credential}")
        end

        def claude_oauth!
          "ClaudeOauth".safe_constantize ||
            raise(ChatProviders::ConfigurationError, "Claude provider plugin is not installed")
        end

        def codex_oauth!
          "CodexOauth".safe_constantize ||
            raise(ChatProviders::ConfigurationError, "Codex provider plugin is not installed")
        end

        def oauth_exchange_error?(error)
          error.is_a?(ChatProviders::ConfigurationError) ||
            error.class.name.in?([ "ClaudeOauth::Error", "CodexOauth::Error" ])
        end

        def log_oauth_exchange_failure(provider:, response:, reason:, message:)
          safe_message = reason.to_s == "upstream_rejected" ? "OAuth provider rejected the exchange." : message

          Rails.logger.warn(
            event: "oauth_exchange_rejected",
            provider: provider,
            response: response,
            reason: reason.to_s,
            message: safe_message
          )
        end

        def credentials_params
          params.expect(user: [ :name, :first_name, :last_name, :handle, :github_handle, :profile_bio, :avatar_url,
                                :profile_company, :profile_website,
                                :profile_location, :role, :agent_provider, :chat_provider, :claude_oauth_token, :codex_auth_mode,
                                :codex_api_key, :codex_auth_json, :gemini_api_key, :muse_api_key, :github_token,
                                :agent_max_turns, :recent_chats_group_size, :scheduling_paused, :mobile_chat_auto_hide_header, :question_eagerness,
                                :question_answer_timeout_seconds, :auto_approve_mode, :locale,
                                { provider_availability_pause_thresholds: User.agent_providers.map(&:to_sym) } ])
        end

        def update_user_and_handle(attrs, requested_handle, handle_submitted:)
          Current.user.transaction do
            Current.user.update!(attrs)
            HandleRegistry.rename!(owner: Current.user, handle: requested_handle) if handle_submitted && requested_handle != Current.user.handle
          end
          true
        rescue ActiveRecord::RecordInvalid => error
          error.record.errors.each { |item| Current.user.errors.add(:handle, item.message) } if error.record.is_a?(Handle)
          false
        rescue ActiveRecord::RecordNotUnique
          Current.user.errors.add(:handle, :taken)
          false
        end

        def onboarding_in_progress?
          !Current.user.first_run_setup_complete?
        end

        def provider_param
          provider = params[:provider].to_s
          return provider if provider.in?(User.agent_providers)

          render_error("validation_failed", I18n.t("api.credentials.unknown_provider"), status: :unprocessable_content)
          nil
        end

        def refresh_provider_availability(provider)
          AgentProviders.for(provider).refresh_usage!(user: Current.user, force: true).tap do
            ::App::ProviderAvailability.broadcast_changed(user: Current.user, provider: provider)
          end
        rescue AgentProviders::ConfigurationError
          ::App::ProviderAvailability.broadcast_changed(user: Current.user, provider: provider)
          nil
        end

        def refresh_affected_provider_availability(changed_attributes)
          changed = changed_attributes.map(&:to_sym)

          Syrus::Plugin::ServiceProvider.providers(:agent_provider).each do |provider_class|
            next if (provider_class.credential_attributes & changed).empty?

            provider = provider_class.provider_key
            refresh_provider_availability(provider)
            ProviderAvailabilityWakeup.call(provider: provider, user: Current.user)
          end
        end

        def commit_provider_recovery!(provider, account)
          return unless account

          ProviderCredentialRecovery.commit!(user: Current.user, provider: provider, provider_account: account)
        end

        def blank_write_only_value?(key, value)
          User::CLEARABLE_CREDENTIALS.key?(key.to_s) && (value.nil? || (value.is_a?(String) && value.blank?))
        end
      end
    end
  end
end
