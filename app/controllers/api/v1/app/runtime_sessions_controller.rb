module Api
  module V1
    module App
      # Operator-facing surface for DOC-17 Runtime Sessions, backing the
      # Coding Mode right-sidebar Runtime panel. Read paths (index/show/logs)
      # mirror the runtime_* MCP tools' own resolution and JSON shape
      # (RuntimeSessionPresenter) so the agent and the human panel see the
      # same state; take_control/release_control are the operator's side of
      # DOC-17's Shared Human/Agent Control, acquiring/releasing leases with
      # owner: "user" instead of "agent".
      class RuntimeSessionsController < BaseController
        DEFAULT_LOG_LIMIT = 200
        MAX_LOG_LIMIT = 500

        before_action :require_coding_mode_feature
        before_action :find_chat_session
        before_action :require_runtime_capable_chat
        before_action :find_runtime_session, except: [ :index ]

        before_action :check_action_target, only: %i[take_control release_control capture logs], if: -> { params.key?(:action_revision) }

        # GET /api/v1/app/chats/:chat_id/runtime_sessions
        def index
          records = @chat_session.runtime_sessions.order(:created_at).to_a
          RuntimeSessions::LivenessReconciler.reconcile_all!(records)
          ActiveRecord::Associations::Preloader.new(records:, associations: :active_input_leases).call
          connected = RuntimeSessions::LiveStream.connected_workers_for(records)
          payload = { runtime_sessions: records.map { |session| session_payload(session, reconcile_liveness: false, connected_workers: connected) } }
          # The panel polls this; unchanged payloads answer 304 with no body.
          render json: payload if stale?(etag: payload)
        end

        # GET /api/v1/app/chats/:chat_id/runtime_sessions/:id
        def show
          render json: session_payload(@runtime_session)
        end

        # GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/logs
        def logs
          cursor = params[:cursor].presence || 0
          limit = clamped_log_limit
          result = with_runtime_provider(@runtime_session) { |provider| provider.logs(@runtime_session.id, cursor, { limit: limit }) }
          render json: bound_log_result(result, cursor, limit)
        rescue RuntimeSessionProviders::ConfigurationError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        # POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/capture
        def capture
          result = with_runtime_provider(@runtime_session) { |provider| provider.snapshot(@runtime_session.id, artifact_type: params[:artifact_type]) }
          if result.is_a?(Hash) && (result[:error] || result["error"])
            return render_error("capture_failed", I18n.t("api.runtime_sessions.capture_failed"), status: :unprocessable_content)
          end
          render json: { runtime_session: session_payload(@runtime_session.reload) }
        rescue RuntimeSessionProviders::ConfigurationError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        rescue StandardError => e
          render_error("server_error", "Could not capture a runtime artifact: #{e.message}", status: :unprocessable_content)
        end

        # GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/frame
        def frame
          document = Document.find_by(id: @runtime_session.metadata["latest_frame_document_id"])
          raise ActiveRecord::RecordNotFound, "No captured frame for this Runtime Session" unless document&.file&.attached?

          send_secure_blob(document.file.blob, immutable: params[:latest_frame_at].present?)
        end

        # GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/stream
        # Live media from the session's relay media channel. The output format
        # follows the frames' codec metadata (RuntimeSessions::LiveStream::Codecs;
        # MJPEG as multipart/x-mixed-replace today). Same auth/authorization as
        # every other route here; viewers are capped per session and globally.
        def stream
          source = RuntimeSessions::LiveStream.source_for(@runtime_session)
          unless source
            render_error("stream_unavailable", I18n.t("api.runtime_sessions.stream_unavailable"), status: :not_found)
            return
          end

          viewer = RuntimeSessions::LiveStream.registry.attach(@runtime_session.id, source, keepalive: RuntimeSessions::LiveStream.keepalive_for(@runtime_session.id))
          first_frame = viewer.next_frame(timeout: RuntimeSessions::LiveStream::FIRST_FRAME_TIMEOUT)
          codec = first_frame && RuntimeSessions::LiveStream::Codecs.for(first_frame["codec"])
          unless codec
            viewer.close
            if first_frame
              render_error("unsupported_codec", I18n.t("api.runtime_sessions.stream_unsupported_codec", codec: first_frame["codec"]), status: :unsupported_media_type)
            else
              render_error("stream_unavailable", I18n.t("api.runtime_sessions.stream_no_frames"), status: :service_unavailable)
            end
            return
          end

          response.headers["Content-Type"] = codec.content_type
          response.headers["Cache-Control"] = "no-cache, no-store"
          response.headers["X-Accel-Buffering"] = "no"
          body = RuntimeSessions::LiveStream::Body.new(runtime_session_id: @runtime_session.id, viewer: viewer, codec: codec, first_frame: first_frame)
          # The stream can outlive this request by many minutes and only polls
          # the session row; do not pin a pooled DB connection for that long.
          ActiveRecord::Base.connection_pool.release_connection
          self.response_body = body
        rescue RuntimeSessions::LiveStream::CapacityExceeded => e
          render_error("stream_viewer_limit", I18n.t("api.runtime_sessions.stream_viewer_limit"), status: :too_many_requests)
          Rails.logger.info("[RuntimeSessions::LiveStream] #{e.message}")
        end

        # POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/take_control
        # Operator-side runtime_acquire_control (owner: "user"). Always
        # aborts agent control before acquiring the replacement. Actions
        # confirms only the input lease, leaving build and lifecycle alone.
        def take_control
          mode = params[:mode].presence || "input"
          unless RuntimeControlLease::MODES.include?(mode) && mode != "observe_only"
            render_error("validation_failed", "mode must be one of: input, build, lifecycle", status: :unprocessable_content)
            return
          end

          guarded = params.key?(:action_revision)
          return head :conflict if guarded && mode != "input"

          lease = RuntimeControlLease.abort_agent_control!(
            runtime_session: @runtime_session, reason: "operator took control", input_only: guarded,
            guard: guarded ? method(:valid_action_target?) : nil
          ) do
            RuntimeControlLease.acquire!(
              runtime_session: @runtime_session,
              owner: "user",
              owner_ref: "operator:#{Current.user.id}",
              mode: mode,
              reason: params[:reason].presence || "operator took control",
              duration_seconds: params[:duration_seconds]
            )
          end
          return head :conflict unless lease

          render json: { runtime_session: session_payload(@runtime_session.reload), lease: RuntimeSessionPresenter.lease_payload(lease) }
        rescue RuntimeControlLease::Conflict => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue RuntimeSessions::ControlBarrier::Unavailable
          render_error(
            "runtime_control_busy",
            I18n.t("api.runtime_sessions.control_busy"),
            status: :service_unavailable
          )
        end

        # POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/release_control
        # Operator-side runtime_release_control (owner: "user") -- releases
        # the operator's own active lease(s), returning control to the agent.
        def release_control
          released = @runtime_session.with_lock do
            if params.key?(:action_revision)
              check_action_target
              return if performed?

              [ current_user_input_lease.release! ]
            else
              RuntimeControlLease.release_control!(
                runtime_session: @runtime_session, owner: "user", owner_ref: "operator:#{Current.user.id}"
              )
            end
          end
          render json: { runtime_session: session_payload(@runtime_session.reload), released: released.map { |lease| RuntimeSessionPresenter.lease_payload(lease) } }
        end

        # POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/renew_control
        # Heartbeat for the Runtime panel's Take Control button. Leases are
        # intentionally short (RuntimeControlLease::DEFAULT_DURATION/
        # MAX_DURATION are 30s/60s, per DOC-17's "short-lived and
        # auto-expire") so a sustained operator session extends its own
        # still-active lease in place instead of losing control mid-task.
        # Only ever touches the operator's own lease -- there is nothing to
        # renew if the agent holds it or it has already lapsed.
        def renew_control
          lease = @runtime_session.runtime_control_leases.active.held_by("user")
            .where(owner_ref: "operator:#{Current.user.id}").first
          unless lease
            render_error("validation_failed", "You do not currently hold control of this runtime session.", status: :unprocessable_content)
            return
          end

          lease.renew!(duration_seconds: params[:duration_seconds])
          render json: { runtime_session: session_payload(@runtime_session.reload), lease: RuntimeSessionPresenter.lease_payload(lease) }
        rescue RuntimeControlLease::NotRenewable => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        # POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/input
        # Operator-side runtime_input. The Runtime panel may only deliver
        # pointer/keyboard/text events while the current operator holds an
        # active user input lease; the provider still performs its own lease
        # check with caller ownership metadata before touching the target.
        def input
          event = params[:event]
          unless event.is_a?(ActionController::Parameters) || event.is_a?(Hash)
            render_error("validation_failed", "event must be an object", status: :unprocessable_content)
            return
          end

          lease = current_user_input_lease
          unless lease
            RuntimeControlLease.audit_input_rejected!(runtime_session: @runtime_session, event: input_event_hash(event))
            render_error("validation_failed", "You must take input control before sending runtime input.", status: :unprocessable_content)
            return
          end

          payload = input_event_hash(event).merge(
            "_runtime_control_owner" => "user",
            "_runtime_control_owner_ref" => "operator:#{Current.user.id}"
          )
          result = with_runtime_provider(@runtime_session) { |provider| provider.input(@runtime_session.id, payload) }
          if provider_input_error?(result)
            render_error("validation_failed", provider_input_error_message(result), status: :unprocessable_content)
            return
          end

          render json: { result: result, runtime_session: session_payload(@runtime_session.reload) }
        rescue RuntimeSessionProviders::ConfigurationError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        rescue StandardError => e
          render_error("server_error", "Could not deliver runtime input: #{e.message}", status: :unprocessable_content)
        end

        private

        def check_action_target
          head :conflict unless valid_action_target?
        end

        def valid_action_target?
          available = ::Actions::Providers::Runtime.available(@runtime_session, Current.user, params[:action_revision])
          params[:action_account].to_s == Current.user.id.to_s && available[action_name]
        end

        def require_coding_mode_feature
          render_error("feature_disabled", "Coding Mode is not enabled on this instance.", status: :not_found) unless Feature.coding_mode_enabled?
        end

        def find_chat_session
          @chat_session = Current.user.accessible_chat_sessions.active.find(params[:chat_id])
        end

        def require_runtime_capable_chat
          render_error("not_found", "Runtime Sessions are not available in Local Mode chats.", status: :not_found) unless @chat_session.runtime_sessions_supported?
        end

        def find_runtime_session
          @runtime_session = @chat_session.runtime_sessions.find(params[:id])
        end

        def provider_for(runtime_session)
          liveness = RuntimeSessions::LivenessReconciler.reconcile!(runtime_session)
          if liveness.dead?
            raise RuntimeSessionProviders::ConfigurationError,
              "Runtime session is no longer live: #{runtime_session.reload.last_error}. Start it again to recover."
          end
          if liveness.inconclusive?
            raise RuntimeSessionProviders::ConfigurationError,
              "Could not verify runtime session liveness after #{RuntimeSessions::LivenessReconciler::PROBE_ATTEMPTS} attempts: #{liveness.error.class}: #{liveness.error.message}. Retry the action."
          end

          RuntimeSessionProviders.for(runtime_session.provider_key).new
        end

        def with_runtime_provider(runtime_session)
          yield provider_for(runtime_session)
        rescue RuntimeSessionProviders::ConfigurationError
          raise
        rescue StandardError => error
          RuntimeSessions::LivenessReconciler.reconcile!(runtime_session, diagnostic_error: error, use_cache: false)
          raise
        end

        def session_payload(runtime_session, reconcile_liveness: true, connected_workers: nil)
          RuntimeSessionPresenter.session_payload(runtime_session, reconcile_liveness: reconcile_liveness, connected_workers: connected_workers).merge(
            active_user_input_lease: RuntimeSessionPresenter.lease_payload(current_user_input_lease(runtime_session))
          )
        end

        def current_user_input_lease(runtime_session = @runtime_session)
          runtime_session.active_user_input_lease("operator:#{Current.user.id}")
        end

        # Enforce the limit on the response itself when the provider ignored
        # it. Only line-index (integer) cursors can be advanced safely; the
        # client then picks the remainder up on its next poll.
        def bound_log_result(result, cursor, limit)
          return result unless result.is_a?(Hash)

          entries = result[:entries] || result["entries"]
          return result unless entries.is_a?(Array) && entries.size > limit
          return result unless cursor.to_s.match?(/\A\d+\z/)

          { entries: entries.first(limit), cursor: cursor.to_i + limit }
        end

        # Providers may ignore `limit`, so bound it here rather than trusting
        # the client value.
        def clamped_log_limit
          requested = params[:limit].to_i
          requested.positive? ? [ requested, MAX_LOG_LIMIT ].min : DEFAULT_LOG_LIMIT
        end

        def input_event_hash(event)
          event.respond_to?(:to_unsafe_h) ? event.to_unsafe_h : event.to_h
        end

        def provider_input_error?(result)
          error = result.is_a?(Hash) ? result[:error] || result["error"] : nil
          error.present? && error != false
        end

        def provider_input_error_message(result)
          return "Runtime provider rejected the input event." unless result.is_a?(Hash)

          result[:message].presence ||
            result["message"].presence ||
            result[:error].presence ||
            result["error"].presence ||
            "Runtime provider rejected the input event."
        end
      end
    end
  end
end
