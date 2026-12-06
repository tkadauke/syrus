module Api
  module V1
    module App
      class AuthController < BaseController
        skip_before_action :require_authentication,
                           only: %i[status signup create_session create_user create_password validate_password update_password]
        # Mirrors the HTML fallback controllers' limits (SessionsController /
        # PasswordsController); these JSON endpoints are the ones the React
        # forms actually hit, so they need the same brute-force brake.
        rate_limit to: 10, within: 3.minutes,
                   only: %i[create_session create_password validate_password update_password],
                   if: -> { AuthRateLimit.enabled? },
                   with: -> { render_error("rate_limited", "Try again later.", status: :too_many_requests) }

        def status
          resume_session

          render json: AppApi::PublicAuthState.new(
            user: Current.user,
            invitation_token: params[:token]
          ).as_json
        end

        def signup
          invitation = invitation_from_params
          render json: {
            allowed: signup_allowed?(invitation),
            first_signup: User.count.zero?,
            signups_open: AppSetting.signups_open?,
            invitation: invitation&.usable? ? invitation_payload(invitation) : nil
          }
        end

        def create_session
          credentials = params.permit(:email_address, :password)
          user = User.authenticate_by(credentials)

          if user
            reconcile_public_locale(user)
            start_new_session_for(user)
            render json: { redirect_to: after_authentication_path }
          else
            render_error("invalid_credentials", I18n.t("api.auth.invalid_credentials"), status: :unprocessable_content)
          end
        end

        def destroy_session
          if Current.session.is_a?(TokenSession)
            render_error(
              "token_session_not_destroyable",
              "Bearer tokens authenticate requests but do not create a browser session to sign out.",
              status: :unprocessable_content
            )
            return
          end

          terminate_session
          render json: { redirect_to: new_session_path }
        end

        def create_user
          invitation = invitation_from_user_params
          attributes = user_params.except(:invitation_token)
          attributes.delete(:locale) unless User::LOCALES.include?(attributes[:locale])
          result = Signups::Creator.call(
            attributes: attributes,
            invitation: invitation
          )
          user = result.user

          if result.created?
            start_new_session_for(user)
            render json: { redirect_to: after_authentication_path, message: signup_notice(user) }, status: :created
          elsif result.forbidden?
            render_signup_forbidden
          else
            render_error("validation_failed", user.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        def create_password
          if user = User.find_by(email_address: params[:email_address])
            PasswordsMailer.with(locale: user.locale).reset(user).deliver_later
          end

          render json: {
            message: I18n.t("api.auth.password_reset_sent"),
            redirect_to: new_session_path
          }
        end

        def validate_password
          User.find_by_password_reset_token!(params[:token])
          render json: { usable: true }
        rescue ActiveSupport::MessageVerifier::InvalidSignature
          render_invalid_password_token
        end

        def update_password
          user = User.find_by_password_reset_token!(params[:token])
          password_params = params.permit(:password, :password_confirmation)

          user.with_lock do
            # Re-resolve after acquiring the row lock. A competing reset changes
            # password_digest and invalidates this token before the loser writes.
            raise ActiveSupport::MessageVerifier::InvalidSignature unless User.find_by_password_reset_token!(params[:token]).id == user.id

            if password_params[:password].present? && user.update(password_params)
              user.sessions.destroy_all
              render json: { message: I18n.t("api.auth.password_reset_success"), redirect_to: new_session_path }
            else
              render_error("validation_failed", user.errors.full_messages.to_sentence.presence || I18n.t("api.auth.password_mismatch"), status: :unprocessable_content)
            end
          end
        rescue ActiveSupport::MessageVerifier::InvalidSignature
          render_invalid_password_token
        end

        private

        def render_invalid_password_token
          render_error("invalid_token", I18n.t("api.auth.token_invalid"), status: :unprocessable_content)
        end

        def user_params
          params.expect(user: [ :email_address, :password, :password_confirmation, :invitation_token, :locale ])
        end

        def invitation_from_params
          token = params[:token].to_s.presence
          return unless token

          Invitation.find_by(token: token)
        end

        def invitation_from_user_params
          token = user_params[:invitation_token].to_s.presence
          return unless token

          Invitation.find_by(token: token)
        end

        def signup_allowed?(invitation)
          invitation&.usable? || User.count.zero? || AppSetting.signups_open?
        end

        def render_signup_forbidden
          render_error("signup_closed", I18n.t("api.auth.signup_closed"), status: :forbidden)
        end

        def signup_notice(user)
          return I18n.t("api.auth.welcome_admin") if user.admin?

          I18n.t("api.auth.welcome")
        end

        def reconcile_public_locale(user)
          locale = params[:locale].to_s
          user.update!(locale: locale) if User::LOCALES.include?(locale)
        end

        def invitation_payload(invitation)
          {
            token: invitation.token,
            email_address: invitation.email_address,
            invited_by_email: invitation.invited_by.email_address
          }
        end
      end
    end
  end
end
