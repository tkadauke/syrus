require "mcp"

module Mcp::Tools
  class RuntimeStartTool < MCP::Tool
    extend RuntimeSessionToolSupport

    tool_name "runtime_start"

    description <<~DESC
      Start a new Runtime Session (DOC-17) for a repository attached to this
      chat -- a live dev server/app/process the agent and operator can both
      observe and (with a control lease) interact with. Select an attached
      product repository with `repository_id` or `repository_slug`; omission
      is allowed only when the chat has one repository. Auto-detects a provider
      from the selected repository checkout when `provider` is omitted. The
      first session started for a chat becomes its primary session.
      In a one-off coworker Job, creation and reuse are isolated to that Job;
      the destination chat remains an observation link, not an ownership scope.
    DESC

    input_schema(
      properties: {
        provider: {
          type: "string",
          description: "Runtime session provider key (e.g. \"browser\" or \"cli_tui\"). " \
                       "Auto-detected from the repository checkout when omitted."
        },
        repository_id: {
          type: "integer",
          description: "ID of the attached repository to run. Mutually exclusive with repository_slug."
        },
        repository_slug: {
          type: "string",
          description: "Attached repository slug in owner/name form. Mutually exclusive with repository_id."
        },
        name: {
          type: "string",
          description: "Optional display name for the session. Defaults to the provider's display name."
        },
        options: {
          type: "object",
          description: "Provider-specific start options (e.g. { \"port\": 3001 } for browser or " \
                       "{ \"columns\": 100, \"rows\": 30 } for cli_tui)."
        }
      }
    )

    class << self
      def call(provider: nil, repository_id: nil, repository_slug: nil, name: nil, options: nil, server_context:)
        chat_session, owner, guard = runtime_context_from(server_context)
        return guard if guard
        return Mcp::Tools.invalid("runtime_start requires a chat context") unless chat_session
        run = runtime_run_from(server_context)

        repository, repository_error = resolve_runtime_repository(
          chat_session, repository_id: repository_id, repository_slug: repository_slug
        )
        return repository_error if repository_error

        begin
          ChatWorkspace.materialize_repository!(chat_session, repository)
        rescue StandardError => error
          return Mcp::Tools.invalid(
            "failed to prepare repository workspace for runtime: #{error.class}: #{error.message}"
          )
        end

        workspace_path = runtime_workspace_path(chat_session, repository, owner).to_s
        source_path = ChatWorkspace.repo_path_for(chat_session, repository)
        unless workspace_path.present? && (source_path.directory? || File.directory?(workspace_path))
          return Mcp::Tools.invalid("no repository workspace for this chat yet: attach the repository first, or wait for the Coding Mode checkout to finish preparing")
        end

        config = normalize_options(options).merge(chat_session: chat_session, workspace_path: workspace_path)
        detection_workspace_path = source_path.directory? ? source_path.to_s : workspace_path
        provider_class, error = resolve_provider_class(
          provider, repository, config.merge(workspace_path: detection_workspace_path)
        )
        return error if error

        runtime_session = find_or_create_runtime_session(
          chat_session:, owner:, run:, repository:, provider_class:, workspace_path:, name:, config:
        )

        current = RuntimeSessions::Operation.reconcile_expired!(runtime_session)
        if current&.fetch("state", nil) == "active"
          state = runtime_session.reload.state
          return Mcp::Tools.success(runtime_session_payload(runtime_session)) if state == "starting"

          return Mcp::Tools.invalid("runtime session startup/revalidation is already in progress; retry runtime_start")
        end
        was_running = runtime_session.reload.state == "running"
        runtime_session.update!(state: "starting", last_error: nil) unless was_running
        operation = RuntimeSessions::Operation.new(session: runtime_session, kind: :startup)
        result = operation.call do
          ensure_runtime_job_active!(owner)
          source = refresh_runtime_source(chat_session, repository, owner)
          previous_revision = runtime_session.metadata["source_revision"]
          source_changed = previous_revision.present? && previous_revision != source.fetch(:source_revision)
          provider = provider_class.new
          if was_running
            begin
              provider_live = provider.session_live?(runtime_session.id)
              next source if provider_live && !source_changed

              unless provider_live
                raise RuntimeSessionProviders::ConfigurationError,
                      "#{provider_class.display_name} provider session is no longer live"
              end
            rescue StandardError => error
              operation.record_stale!(error)
            end
            stop_stale_provider_resource(provider, runtime_session)
          end

          provider_result = provider.start_session(workspace_path, config.merge(runtime_session: runtime_session))
          unless runtime_job_active?(owner)
            provider.stop_session(runtime_session.id)
            raise RuntimeSessionProviders::ConfigurationError, "the owning Job became terminal during Runtime startup"
          end
          source.merge(provider_result.respond_to?(:to_h) ? provider_result.to_h : {})
        end
        return Mcp::Tools.invalid("failed to start runtime session: #{result.error.message}") if result.error && !result.timed_out?
        return Mcp::Tools.invalid(result.error) if result.timed_out?

        Mcp::Tools.success(runtime_session_payload(runtime_session.reload))
      rescue RuntimeSessions::Operation::AlreadyActive
        if was_running
          return Mcp::Tools.invalid("runtime session startup/revalidation is already in progress; retry runtime_start")
        end

        Mcp::Tools.success(runtime_session_payload(runtime_session.reload))
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      end

      private

      # Runtime operation locking starts after a RuntimeSession exists. Keep
      # the preceding lookup/create atomic as well so simultaneous starts for
      # the same ownership scope/repository/provider converge on one durable
      # session without allowing another Job or chat to adopt it.
      def find_or_create_runtime_session(chat_session:, owner:, run:, repository:, provider_class:, workspace_path:, name:, config:)
        owner.with_lock do
          runtime_sessions_for(owner)
            .where(repository:, provider_key: provider_class.provider_key, workspace_ref: workspace_path)
            .where.not(state: "stopped").order(created_at: :desc).first || RuntimeSession.create!(
              repository:,
              chat_session:,
              job: owner.is_a?(Job) ? owner : owner.try(:job),
              workflow: run&.workflow,
              run:,
              workspace_ref: workspace_path,
              provider_key: provider_class.provider_key,
              display_name: name.presence || provider_class.display_name,
              capabilities: provider_class.capabilities(repository, config),
              primary: !runtime_sessions_for(owner).active.exists?,
              state: "starting"
            )
        end
      end

      # "Not live" also means "could not reach it": a terminal relay refusing
      # a connection, a dev server missing the connect timeout. The old
      # resource may still be running and owned by this session, and starting
      # the replacement beside it left the session with two provider
      # processes (F167). Stop it first; a resource that is already gone may
      # fail to stop, which must not block recovery.
      def stop_stale_provider_resource(provider, runtime_session)
        provider.stop_session(runtime_session.id)
      rescue StandardError => error
        Rails.logger.info("[RuntimeStartTool] stopping stale runtime session ##{runtime_session.id} failed: #{error.class}: #{error.message}")
      end

      def resolve_provider_class(provider, repository, config)
        if provider.present?
          [ RuntimeSessionProviders.for(provider), nil ]
        else
          detected = RuntimeSessionProviders.detect_for(repository, config)
          return [ nil, Mcp::Tools.invalid("no runtime session provider detected for this repository; specify `provider`.") ] unless detected

          [ detected, nil ]
        end
      rescue RuntimeSessionProviders::ConfigurationError => e
        [ nil, Mcp::Tools.invalid(e.message) ]
      end

      def ensure_runtime_job_active!(owner)
        return unless owner.is_a?(Job)
        return unless owner.reload.state.in?(Job::TERMINAL_STATES)

        raise RuntimeSessionProviders::ConfigurationError, "cannot start a Runtime for a terminal Job"
      end

      def runtime_job_active?(owner)
        !owner.is_a?(Job) || !owner.reload.state.in?(Job::TERMINAL_STATES)
      end

      def runtime_workspace_path(chat_session, repository, owner)
        return ChatWorkspace.runtime_workspace_path_for(chat_session, repository) unless owner.is_a?(Job)

        ChatWorkspace.runtime_workspace_path_for(chat_session, repository, ownership_scope: owner)
      end

      def refresh_runtime_source(chat_session, repository, owner)
        return ChatWorkspace.refresh_runtime_source!(chat_session, repository) unless owner.is_a?(Job)

        ChatWorkspace.refresh_runtime_source!(chat_session, repository, ownership_scope: owner)
      end
    end
  end
end
