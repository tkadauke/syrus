module Api
  module V1
    module App
      class AccountSecurityController < BaseController
        before_action :require_recent_identity_confirmation, only: :update
        rate_limit to: 10, within: 3.minutes,
                   only: %i[confirm_password passkey_options confirm_passkey],
                   if: -> { AuthRateLimit.enabled? },
                   with: -> { render_error("rate_limited", I18n.t("api.account_security.rate_limited"), status: :too_many_requests) }

        def show
          render json: security_state
        end

        def confirm_password
          unless Current.user.authenticate(params[:password].to_s)
            return render_error("invalid_password", I18n.t("api.account_security.invalid_password"), status: :unprocessable_content)
          end

          confirm_identity
          render json: security_state
        end

        def passkey_options
          return render_error("passkey_unavailable", I18n.t("api.account_security.passkey_unavailable"), status: :unprocessable_content) unless Current.user.passkeys.exists?

          options = WebAuthn::Credential.options_for_get(
            allow: Current.user.passkeys.pluck(:external_id).map { |id| { id:, type: "public-key" } },
            user_verification: "required"
          )
          PasskeyChallenge.create_for!(type: "sudo", challenge: options.challenge, user: Current.user)
          render json: options.as_json
        end

        def confirm_passkey
          challenge = PasskeyChallenge.valid.for_type("sudo").find_by(user: Current.user, challenge: params[:challenge])
          return render_error("invalid_credential", I18n.t("api.account_security.invalid_passkey"), status: :unprocessable_content) unless challenge

          credential = WebAuthn::Credential.from_get(params.require(:credential).to_unsafe_h)
          passkey = Current.user.passkeys.find_by(external_id: credential.id)
          return render_error("invalid_credential", I18n.t("api.account_security.invalid_passkey"), status: :unprocessable_content) unless passkey

          credential.verify(challenge.challenge, public_key: passkey.public_key, sign_count: passkey.sign_count)
          passkey.update!(sign_count: credential.sign_count, last_used_at: Time.current)
          challenge.destroy!
          confirm_identity
          render json: security_state
        rescue WebAuthn::Error
          render_error("invalid_credential", I18n.t("api.account_security.invalid_passkey"), status: :unprocessable_content)
        end

        def update
          attributes = account_params.to_h
          if Current.user.update(attributes)
            render json: { user: { email_address: Current.user.email_address }, message: I18n.t("api.account_security.updated") }
          else
            render_error("validation_failed", Current.user.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        private

        def account_params
          params.permit(:email_address, :password, :password_confirmation)
        end

        def security_state
          providers = Current.user.sign_in_identities.map(&:provider).uniq.filter_map do |key|
            provider = SignInProviders.find(key)
            next unless provider

            { key:, display_name: provider.display_name, href: sign_in_provider_path(provider: key, sudo: "1") }
          end
          {
            sudo_mode: identity_recently_confirmed?,
            expires_in: identity_recently_confirmed? ? (session[:identity_confirmed_at].to_i + SUDO_MODE_WINDOW.to_i - Time.current.to_i).clamp(0, SUDO_MODE_WINDOW.to_i) : 0,
            password: Current.user.password_digest.present?,
            passkey: Current.user.passkeys.exists?,
            sign_in_providers: providers
          }
        end
      end
    end
  end
end
