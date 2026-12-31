module Api
  module V1
    module App
      # The desktop app auto-provisions its menu-bar Bearer token from the
      # signed-in web session so users never paste a token by hand.
      # Returns the existing token when one is set: `api_token` is
      # deterministic-encrypted (recoverable), and rotating here would break
      # the CLI and every other device sharing ~/.syrus/credentials.
      class DesktopTokensController < BaseController
        def create
          # Serialize provisioning with creating Default on the credentials page.
          token, created = Current.user.with_lock do
            existing = Current.user.api_token.presence
            [ existing || Current.user.generate_api_token!, existing.nil? ]
          end
          render json: { api_token: token, created: created }, status: created ? :created : :ok
        end
      end
    end
  end
end
