module Api
  module V1
    module App
      class TerminalSessionsController < Syrus::Host::AppController
        before_action :require_admin, only: :create

        # Sessions only: the 5s poll must not carry the workspace picker's
        # candidates. Those come from #workspaces when the picker opens.
        def index
          scope = ::Terminal::Session.running_for(Syrus::Host::Current.user)
          sessions = scope.order(started_at: :desc).to_a
          return unless stale?(etag: [ "terminal-sessions", Syrus::Host::Current.user.id, sessions.map { |s| [ s.id, s.updated_at.to_f ] } ])

          owned = ::Terminal::SessionActions.scope(Syrus::Host::Current.user).running.ids.to_set
          render json: { sessions: sessions.map { |session| session_json(session).merge(managed: !owned.include?(session.id)) } }
        end

        def workspaces
          render json: { workspaces: ::Terminal::WorkspaceCandidates.for(user: Syrus::Host::Current.user, query: params[:query]) }
        end

        def create
          availability = selected_workflow ? workflow_workspace_availability : nil
          if availability && !availability.available?
            return render_error("validation_failed", availability.reason, status: :unprocessable_content)
          end

          session = ::Terminal::Session.create!(
            user: Syrus::Host::Current.user,
            **session_attributes(availability),
            auth_token: SecureRandom.hex(32),
            started_at: Time.current
          )
          TerminalSessionJob.set(queue: session.target_queue_name).perform_later(session.id)

          render json: { session: session_json(session) }, status: :created
        end

        def show
          render json: { session: session_json(find_session) }
        end

        def kill
          destroy
        end

        # Polled by the chrome to badge the nav entry (badge_api_path).
        def open_count
          render json: { count: ::Terminal::Session.running_for(Syrus::Host::Current.user).count }
        end

        def destroy
          session = ::Terminal::KillSession.call(find_session)

          render json: { session: session_json(session) }
        end

        def terminate
          change_session("terminate") { |session| ::Terminal::KillSession.call(session) }
        end

        def remove
          change_session("remove", finished: true, &:destroy!)
        end

        def rename
          name = params[:name]
          return head :unprocessable_content unless name.is_a?(String) && name.strip.length.between?(1, 120)

          change_session("rename") do |session|
            raise Syrus::Host::Actions::Stale if session.name == name.strip

            session.update!(name: name.strip)
          end
        end

        private

        def change_session(key, finished: false)
          provider = ::Terminal::SessionActions
          target = { type: "terminal", id: params[:id], revision: params[:revision] }
          Syrus::Host::Actions.with_targets!(
            provider:, command: "terminal.sessions.#{key}", account: params[:account],
            targets: [ target ], type: "terminal", scope: provider.method(:scope),
            eligible: ->(_, session) { session.finished? == finished }, revision: provider.method(:revision)
          ) { |_, sessions| yield sessions.first }
          render json: { ok: true }
        rescue Syrus::Host::Actions::Stale
          head :conflict
        end

        def find_session
          ::Terminal::Session.where(user: Syrus::Host::Current.user).find(params[:id])
        end

        def session_json(session)
          ::Terminal::SessionSerializer.render(session)
        end

        def selected_candidate
          return @selected_candidate if defined?(@selected_candidate)

          key = terminal_session_params[:candidate_key]
          return @selected_candidate = nil if key.blank?

          @selected_candidate = ::Terminal::WorkspaceCandidates.find(user: Syrus::Host::Current.user, key: key)
          raise ActiveRecord::RecordNotFound, "terminal workspace candidate not found" unless @selected_candidate

          @selected_candidate
        end

        def selected_workflow
          return @selected_workflow if defined?(@selected_workflow)
          return @selected_workflow = selected_candidate_workflow if selected_candidate

          workflow_id = terminal_session_params[:workflow_id]
          return @selected_workflow = nil if workflow_id.blank?

          @selected_workflow = Syrus::Host::Current.user.workflows.find(workflow_id)
        end

        def selected_chat_session
          return @selected_chat_session if defined?(@selected_chat_session)
          return @selected_chat_session = selected_candidate_chat_session if selected_candidate

          @selected_chat_session = nil
        end

        def session_attributes(availability = nil)
          if selected_candidate
            candidate_workflow = selected_workflow
            candidate_availability = candidate_workflow ? (availability || workflow_workspace_availability) : nil
            return {
              workflow: candidate_workflow,
              chat_session: selected_chat_session,
              name: terminal_session_params[:name].presence || selected_candidate.fetch(:label),
              working_directory: candidate_availability&.working_directory || selected_candidate.fetch(:working_directory),
              worker_hostname: selected_candidate[:worker_hostname],
              worker_storage_key: selected_candidate[:worker_storage_key],
              queue_name: candidate_availability&.queue_name.presence || selected_candidate[:queue_name],
              workspace_kind: selected_candidate.fetch(:kind)
            }
          end

          {
            workflow: selected_workflow,
            chat_session: nil,
            name: terminal_session_params[:name].presence || selected_workflow&.slug || "Scratch",
            working_directory: working_directory(availability),
            worker_hostname: selected_workflow&.worker_hostname,
            worker_storage_key: selected_workflow&.worker_storage_key,
            queue_name: availability&.queue_name.presence || selected_workflow&.runs&.reorder(created_at: :desc)&.first&.resume_worker_queue,
            workspace_kind: selected_workflow ? "workflow" : "scratch"
          }
        end

        def selected_candidate_workflow
          workflow_id = selected_candidate[:workflow_id]
          return if workflow_id.blank?

          Syrus::Host::Current.user.workflows.find(workflow_id)
        end

        def selected_candidate_chat_session
          chat_id = selected_candidate[:chat_session_id]
          return if chat_id.blank?

          Syrus::Host::Current.user.accessible_chat_sessions.active.find(chat_id)
        end

        def workflow_workspace_availability
          @workflow_workspace_availability ||= ::Terminal::WorkspaceAvailability.for(selected_workflow)
        end

        def working_directory(availability = nil)
          if selected_workflow
            (availability || workflow_workspace_availability).working_directory
          else
            Rails.root.to_s
          end
        end

        def terminal_session_params
          return params.permit(:candidate_key, :workflow_id, :name) unless params[:terminal_session].is_a?(ActionController::Parameters)

          params.require(:terminal_session).permit(:candidate_key, :workflow_id, :name)
        end
      end
    end
  end
end
