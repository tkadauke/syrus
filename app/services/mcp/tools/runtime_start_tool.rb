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
      first session started for a chat becomes its primary session. Initial
      session creation needs no lease; restarting or revalidating an existing
      session requires an active agent-owned `lifecycle` control lease.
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
        chat_session, guard = runtime_chat_session_from(server_context)
        return guard if guard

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

        workspace_path = ChatWorkspace.runtime_workspace_path_for(chat_session, repository).to_s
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

        runtime_session, created = find_or_create_runtime_session(
          chat_session:, repository:, provider_class:, workspace_path:, name:, config:
        )

        # An overlapping caller may observe the initial creation already in
        # progress. Reporting that operation performs no provider mutation and
        # needs no lease; this keeps concurrent initial creation possible.
        current = RuntimeSessions::Operation.current(runtime_session)
        if active_operation?(current)
          state = runtime_session.reload.state
          if state == "starting"
            return Mcp::Tools.success(
              runtime_session_payload(runtime_session, reconcile_liveness: false).merge(control_lease: nil)
            )
          end

          return Mcp::Tools.invalid("runtime session startup/revalidation is already in progress; retry runtime_start")
        end

        # The first provider start creates the resource before a lease could
        # be acquired. A concurrent caller can find that new `starting`
        # session before its operation is recorded; it is still competing for
        # the same initial start, and Operation will serialize the callers.
        # Every later start/revalidation mutates an existing resource and
        # therefore requires lifecycle control.
        initial_start = created || (runtime_session.state == "starting" && current.nil?)
        lease = require_runtime_control(runtime_session, "lifecycle", chat_session) unless initial_start
        RuntimeSessions::Operation.reconcile_expired!(runtime_session)
        was_running = runtime_session.reload.state == "running"
        operation = RuntimeSessions::Operation.new(
          session: runtime_session,
          kind: :startup,
          lease: lease,
          active_state: was_running ? nil : "starting",
          clear_error: !was_running
        )
        liveness = RuntimeSessions::LivenessReconciler.reconcile!(runtime_session, use_cache: false) if was_running
        if liveness&.inconclusive?
          return Mcp::Tools.invalid(
            "could not verify runtime session liveness after #{RuntimeSessions::LivenessReconciler::PROBE_ATTEMPTS} attempts: " \
            "#{liveness.error.class}: #{liveness.error.message}; retry runtime_start"
          )
        end
        abandoned_operation = %w[abandoned_after_restart superseded_cleanup_failed].include?(current&.fetch("outcome", nil))
        result = operation.call(on_superseded: ->(_value) { provider_class.new.stop_session(runtime_session.id) }) do
          source = ChatWorkspace.refresh_runtime_source!(chat_session, repository)
          previous_revision = runtime_session.metadata["source_revision"]
          source_changed = previous_revision.present? && previous_revision != source.fetch(:source_revision)
          provider = provider_class.new
          if abandoned_operation
            stop_stale_provider_resource(provider, runtime_session)
            operation.record_cleanup!("startup reconciliation cleaned up any resource left by the abandoned provider operation")
          end
          if was_running
            next source if liveness.live? && !source_changed

            stop_stale_provider_resource(provider, runtime_session) if liveness.dead? || source_changed
          end

          provider_result = provider.start_session(workspace_path, config.merge(runtime_session: runtime_session))
          source.merge(provider_result.respond_to?(:to_h) ? provider_result.to_h : {})
        end
        return Mcp::Tools.invalid("failed to start runtime session: #{result.error.message}") if result.error && !result.timed_out?
        return Mcp::Tools.invalid(result.error) if result.timed_out?

        payload = RuntimeSessionPresenter.session_payload(runtime_session.reload, reconcile_liveness: false)
        Mcp::Tools.success(payload.merge(control_lease: lease_payload(lease)))
      rescue RuntimeSessions::Operation::AlreadyActive
        if was_running
          return Mcp::Tools.invalid("runtime session startup/revalidation is already in progress; retry runtime_start")
        end

        payload = runtime_session_payload(runtime_session.reload, reconcile_liveness: false)
        Mcp::Tools.success(payload.merge(control_lease: lease_payload(lease)))
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      rescue RuntimeControlLease::ControlRequired => e
        Mcp::Tools.invalid(e.message)
      end

      private

      def active_operation?(operation)
        return false unless operation&.fetch("state", nil) == "active"

        deadline = operation["deadline_at"]
        deadline.present? && Time.iso8601(deadline) > Time.current
      rescue ArgumentError
        false
      end

      # Runtime operation locking starts after a RuntimeSession exists. Keep
      # the preceding lookup/create atomic as well so simultaneous starts for
      # the same chat/repository/provider converge on one durable session.
      def find_or_create_runtime_session(chat_session:, repository:, provider_class:, workspace_path:, name:, config:)
        chat_session.with_lock do
          existing = chat_session.runtime_sessions
            .where(repository:, provider_key: provider_class.provider_key, workspace_ref: workspace_path)
            .where.not(state: "stopped").order(created_at: :desc).first
          return [ existing, false ] if existing

          [ RuntimeSession.create!(
              repository:,
              chat_session:,
              workspace_ref: workspace_path,
              provider_key: provider_class.provider_key,
              display_name: name.presence || provider_class.display_name,
              capabilities: provider_class.capabilities(repository, config),
              primary: !chat_session.runtime_sessions.active.exists?,
              state: "starting"
            ), true ]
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
    end
  end
end
