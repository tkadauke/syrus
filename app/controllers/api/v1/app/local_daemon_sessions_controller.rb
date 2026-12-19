module Api
  module V1
    module App
      class LocalDaemonSessionsController < BaseController
        before_action :require_local_mode_feature
        before_action :find_chat_session

        # GET /api/v1/app/chats/:chat_id/local_daemon_session
        def show
          session = @chat_session.local_daemon_session
          return render_not_found unless session

          render json: { daemon_session: serialize(session) }
        end

        # POST /api/v1/app/chats/:chat_id/local_daemon_session
        # Creates a new daemon session (or re-uses an existing one).
        # Returns the auth_token the CLI uses to authenticate the WebSocket.
        def create
          return render_owner_required unless chat_owner?

          session = @chat_session.local_daemon_session

          if session.nil?
            session = LocalDaemonSession.create!(
              chat_session: @chat_session,
              user: Current.user
            )
          end

          render json: { daemon_session: serialize(session, include_token: true) },
                 status: :created
        end

        # DELETE /api/v1/app/chats/:chat_id/local_daemon_session
        def destroy
          return render_owner_required unless chat_owner?

          session = @chat_session.local_daemon_session
          session&.mark_disconnected!
          session&.destroy!

          head :no_content
        end

        private

        def find_chat_session
          @chat_session = invocation_scoped_chat_scope(Current.user.accessible_chat_sessions).active.find(params[:chat_id])
        end

        def require_local_mode_feature
          render_error("local_mode_disabled", "Local Mode is not enabled.", status: :not_found) unless Feature.local_mode_enabled?
        end

        def chat_owner?
          @chat_session.user_id == Current.user.id
        end

        def render_owner_required
          render_error("forbidden", "Only the chat owner can manage its local daemon session.", status: :forbidden)
        end

        def render_not_found
          render_error("not_found", "No daemon session exists for this chat.", status: :not_found)
        end

        def serialize(session, include_token: false)
          payload = {
            id: session.id,
            chat_session_id: session.chat_session_id,
            connected: session.connected?,
            daemon_repo: session.daemon_repo,
            daemon_branch: session.daemon_branch,
            last_heartbeat_at: session.last_heartbeat_at&.iso8601
          }
          payload[:auth_token] = session.auth_token if include_token
          payload
        end
      end
    end
  end
end
