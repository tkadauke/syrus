module Api
  module V1
    module App
      class PlatformIdentitiesController < BaseController
        def index
          render json: ::App::PlatformIdentitiesPayload.for(Current.user)
        end

        rescue_from Syrus::Host::Actions::Stale, with: -> { head :conflict }

        def destroy
          if params.key?(:action_revision)
            ::Actions::Providers::Account.destroy!("disconnectPlatform", params[:action_account], params[:id], params[:action_revision])
            return head :no_content
          end

          identity = Current.user.platform_identities.find(params[:id])
          identity.destroy!
          render json: ::App::PlatformIdentitiesPayload.for(Current.user).merge(
            message: I18n.t("api.platform_identities.unlinked")
          )
        end

        def linking_token
          platform = params[:platform].to_s
          unless PlatformIdentity.available_platforms.include?(platform)
            return render_error("bad_request", I18n.t("api.platform_identities.unsupported_platform"), status: :bad_request)
          end

          config = PlatformIdentity::PlatformConfig::Base.for(platform)
          unless config.configured?
            return render_error("not_configured", I18n.t("api.platform_identities.not_configured", platform: platform.titleize), status: :unprocessable_entity)
          end

          token = PlatformIdentityLinking.generate(user: Current.user, platform: platform)

          render json: {
            token: token,
            instructions: config.instructions(token)
          }
        end
      end
    end
  end
end
