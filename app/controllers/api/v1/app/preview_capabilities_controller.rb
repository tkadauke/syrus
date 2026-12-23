module Api
  module V1
    module App
      # The server half of the preview capability broker. Only trusted Syrus
      # chrome calls this: it needs the signed-in user's session (with CSRF
      # protection) *and* the signed preview token, and the previewed page --
      # on its own origin, behind a CSP that forbids connections -- has neither.
      # Every action re-derives who may authorize what from the token and the
      # user, never from anything the page sent.
      class PreviewCapabilitiesController < BaseController
        rescue_from PreviewSession::GrantAuthority::Denied do |error|
          render_error(error.code.to_s, error.message, status: error.code == :not_found ? :not_found : :forbidden)
        end
        rescue_from PreviewSession::Capability::Invalid do |error|
          render_error("invalid_capability", error.message, status: :unprocessable_content)
        end
        rescue_from PreviewSession::Broker::Fetch::Failure do |error|
          render_error(error.code.to_s, error.message, status: :bad_gateway)
        end

        # Is there standing (session or always) authority already? Never
        # consumes a once-grant, so chrome can ask before prompting.
        def check
          grant = authority.standing_grant(capability)
          render json: { allowed: grant.present?, grant_id: grant&.id, duration: grant&.duration }
        end

        # Records the decision the user just made in chrome.
        def create
          grant = authority.grant!(capability, params[:duration])
          render json: { grant_id: grant.id, duration: grant.duration, capability: grant.capability, scope: grant.scope_key }, status: :created
        end

        # Spends the authority for a capability chrome performs itself
        # (navigation, download, clipboard): consumes a once-grant.
        def use
          grant = authority.authorize!(capability)
          render json: { ok: true, grant_id: grant.id }
        end

        # Performs a brokered request from the server, without any Syrus or
        # browser credentials, after authorizing it.
        def fetch
          authorization = authority
          needed = capability
          raise PreviewSession::Capability::Invalid, "not_brokered" unless [ PreviewSession::Capability::Network, PreviewSession::Capability::FormSubmit ].any? { |type| needed.is_a?(type) }

          authorization.authorize!(needed)
          result = PreviewSession::Broker::Fetch.new(
            method: needed.http_method,
            url: params[:url].to_s,
            headers: request_headers,
            body: params[:body],
            authorize_origin: lambda { |origin, effective_method|
              # A redirect that rewrote the method to GET is a plain network
              # read; it needs its own GET grant for the destination.
              type = effective_method == needed.http_method ? needed.class : PreviewSession::Capability::Network
              authorization.allowed?(type.new("#{effective_method} #{origin}"))
            }
          ).call
          render json: { status: result.status, headers: result.headers, body: Base64.strict_encode64(result.body), url: result.url }
        end

        def index
          render json: { grants: standing_grants.map { |grant| grant_json(grant) } }
        end

        def destroy
          PreviewCapabilityGrant.live.where(user_id: Current.user.id).find(params[:id]).revoke!
          head :no_content
        end

        # Closing a preview ends its session: this user's session-only and unused
        # once-grants for that viewer stop being honored. Standing ("always")
        # grants belong to the user and repository, not the frame, and stay.
        def end_session
          PreviewCapabilityGrant.live
            .where(user_id: Current.user.id, duration: %w[once session], viewer_id: params[:viewer_id].to_s)
            .find_each(&:revoke!)
          head :no_content
        end

        private

        def authority
          @authority ||= PreviewSession::GrantAuthority.for_token(user: Current.user, token: params[:token].to_s)
        end

        def capability
          PreviewSession::Capability.parse(params[:capability], params.permit(:url, :method).to_h)
        end

        def request_headers
          raw = params[:headers]
          raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h.transform_values(&:to_s) : {}
        end

        def standing_grants
          PreviewCapabilityGrant.live.where(user_id: Current.user.id, duration: "always").order(:id)
        end

        def grant_json(grant)
          { id: grant.id, capability: grant.capability, scope: grant.scope_key, repository_id: grant.repository_id, created_at: grant.created_at }
        end
      end
    end
  end
end
