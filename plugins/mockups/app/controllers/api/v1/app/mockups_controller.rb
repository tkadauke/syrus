module Api
  module V1
    module App
      class MockupsController < Syrus::Host::AppController
        PER_PAGE = 30

        def index
          if params[:schema] == "1"
            render json: { filter_schema: filter_schema }
            return
          end

          filter = Mockups::Filter.from_params(params, user: Syrus::Host::Current.user)
          scope = filter.apply(base_scope).recent_first

          page = [ params[:page].to_i, 1 ].max
          rows = scope.offset((page - 1) * PER_PAGE).limit(PER_PAGE + 1).to_a
          has_next = rows.size > PER_PAGE
          rows = rows.first(PER_PAGE)

          render json: {
            mockups: rows.map { |mockup| summary_json(mockup) },
            filter: filter.as_tree,
            filter_schema: page == 1 ? filter_schema : nil,
            pagination: { page: page, per_page: PER_PAGE, has_next_page: has_next, has_previous_page: page > 1 }
          }
        end

        def show
          mockup = Mockups::Mockup.find_by_ref(params[:id])
          mockup = nil unless mockup && base_scope.exists?(id: mockup.id)
          return render_error("not_found", "Mockup not found.", status: :not_found) if mockup.nil?

          render json: {
            mockup: summary_json(mockup),
            # The panel is core's; this is the same payload the chat sidebar
            # renders, pointed at the chat-independent panel routes.
            panel: Syrus::Host::PreviewPanelRecord::Payload.new(
              mockup.preview_panel,
              scheme: request.ssl? ? "https" : "http",
              include_versions: params[:versions] == "all"
            ).as_json
          }
        end

        def rename
          title = params[:title]
          return head :unprocessable_content unless title.is_a?(String) && title.strip.length.between?(1, 200)

          change_panel("rename") do |panel, service|
            Mockups::Mockup.find_by(preview_panel_id: panel.id)&.update!(title: title.strip)
            service.rename!(title.strip)
          end
        end

        def close
          change_panel("close") { |_panel, service| service.close! }
        end

        private

        def change_panel(command)
          version = params[:version].to_s
          provider = Mockups::PreviewActions
          Syrus::Host::Actions.with_targets!(
            provider: provider, command: "mockups.preview.#{command}", account: params[:account],
            type: "chat_preview", targets: [ { type: "chat_preview", id: params[:id], revision: params[:revision] } ],
            scope: ->(user) { invocation_scoped_chat_scope_for_panels(user) },
            eligible: ->(_user, panel) { panel.preview_panel_versions.exists?(id: version) },
            revision: ->(panel) { provider.revision(panel, version) }
          ) do |_user, panels|
            panel = panels.first
            yield panel, Syrus::Host::PreviewPanelRecord::Service.new(panel)
          end
          render json: { ok: true }
        rescue Syrus::Host::Actions::Stale
          head :conflict
        end

        def invocation_scoped_chat_scope_for_panels(user)
          Mockups::PreviewActions.editable(user).where(chat_session_id: invocation_scoped_chat_scope(user.accessible_chat_sessions).select(:id))
        end

        # A mockup is visible to whoever can see the panel behind it, which is
        # the panel's own rule -- not a second, looser one defined here.
        def base_scope
          Mockups::Mockup
            .accessible_to(Syrus::Host::Current.user)
            .includes(preview_panel: :latest_version)
        end

        def filter_schema
          Syrus::Host::Filters::Schema.for(subject: :mockup, user: Syrus::Host::Current.user)
        end

        def summary_json(mockup)
          version = mockup.preview_panel&.current_version
          {
            id: mockup.id,
            slug: mockup.slug,
            title: mockup.title,
            preview_panel_id: mockup.preview_panel_id,
            chat_session_id: mockup.chat_session_id,
            chat_path: mockup.chat_session_id ? "/chats/#{mockup.chat_session_id}" : nil,
            entry_viewer_kind: version&.entry_viewer_kind || "html",
            file_count: version&.file_count || 0,
            published_at: mockup.published_at&.iso8601,
            updated_at: mockup.updated_at&.iso8601,
            app_path: "/mockups/#{mockup.slug}"
          }
        end
      end
    end
  end
end
