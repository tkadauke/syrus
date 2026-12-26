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
      In a one-off coworker Job, creation and reuse are isolated to that Job;
      the destination chat remains an observation link, not an ownership scope.
      Provider startup may outlive this call's bounded wait. In that case the
      tool returns the still-starting session and operation plus an explicit
      runtime_status polling action; reuse that session instead of starting a
      replacement.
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

        runtime_session, created = find_or_create_runtime_session(
          chat_session:, owner:, run:, repository:, provider_class:, workspace_path:, name:, config:
        )

        # An overlapping caller may observe the initial creation already in
        # progress. Reporting that operation performs no provider mutation and
        # needs no lease; this keeps concurrent initial creation possible.
        current = RuntimeSessions::Operation.reconcile_expired!(runtime_session)
        current ||= RuntimeSessions::Operation.current(runtime_session.reload)
        if active_operation?(current)
          state = runtime_session.reload.state
          if state == "starting"
            return Mcp::Tools.success(async_start_payload(runtime_session, control_lease: nil))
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
        lease = require_runtime_control(runtime_session, "lifecycle", owner) unless initial_start
        RuntimeSessions::Operation.reconcile_expired!(runtime_session)
        was_running = runtime_session.reload.state == "running"
        liveness = RuntimeSessions::LivenessReconciler.reconcile!(runtime_session, use_cache: false) if was_running
        if liveness&.inconclusive?
          return Mcp::Tools.invalid(
            "could not verify runtime session liveness after #{RuntimeSessions::LivenessReconciler::PROBE_ATTEMPTS} attempts: " \
            "#{liveness.error.class}: #{liveness.error.message}; retry runtime_start"
          )
        end
        operation = RuntimeSessions::Operation.new(
          session: runtime_session,
          kind: :startup,
          lease: lease,
          active_state: was_running ? nil : "starting",
          clear_error: !was_running
        )
        abandoned_operation = %w[abandoned_after_restart provider_deadline_exceeded provider_gone superseded_cleanup_failed]
          .include?(current&.fetch("outcome", nil))
        result = operation.call(on_superseded: ->(_value) { provider_class.new.stop_session(runtime_session.id) }) do
          ensure_runtime_job_active!(owner)
          source = refresh_runtime_source(chat_session, repository, owner)
          source_changed = runtime_source_changed?(runtime_session.metadata, source)
          provider = provider_class.new
          if abandoned_operation
            stop_stale_provider_resource(provider, runtime_session)
            operation.record_cleanup!("startup reconciliation cleaned up any resource left by the abandoned provider operation")
          end
          if was_running
            next source if liveness.live? && !source_changed

            stop_stale_provider_resource(provider, runtime_session) if liveness.dead? || source_changed
          end

          start_config = assign_relay_worker!(runtime_session, provider_class, repository, config)
          provider_result = provider.start_session(workspace_path, start_config.merge(runtime_session: runtime_session))
          unless runtime_job_active?(owner)
            provider.stop_session(runtime_session.id)
            raise RuntimeSessionProviders::ConfigurationError, "the owning Job became terminal during Runtime startup"
          end
          source.merge(provider_result.respond_to?(:to_h) ? provider_result.to_h : {})
        end
        return Mcp::Tools.invalid("failed to start runtime session: #{result.error.message}") if result.error && !result.timed_out?
        if result.timed_out?
          return Mcp::Tools.success(async_start_payload(runtime_session.reload, control_lease: lease_payload(lease)))
        end

        payload = RuntimeSessionPresenter.session_payload(runtime_session.reload, reconcile_liveness: false)
        Mcp::Tools.success(payload.merge(control_lease: lease_payload(lease)))
      rescue RuntimeSessions::Operation::AlreadyActive
        if was_running
          return Mcp::Tools.invalid("runtime session startup/revalidation is already in progress; retry runtime_start")
        end

        Mcp::Tools.success(async_start_payload(runtime_session.reload, control_lease: lease_payload(lease)))
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      rescue RuntimeControlLease::ControlRequired => e
        Mcp::Tools.invalid(e.message)
      end

      private

      def active_operation?(operation)
        operation&.fetch("state", nil) == "active"
      end

      def async_start_payload(runtime_session, control_lease:)
        runtime_session_payload(runtime_session, reconcile_liveness: false).merge(
          control_lease: control_lease,
          next_action: {
            tool: "runtime_status",
            arguments: { session_id: runtime_session.id },
            instruction: "Poll this Runtime Session until its state becomes running or failed; do not call runtime_start while the operation is active."
          }
        )
      end

      # Runtime operation locking starts after a RuntimeSession exists. Keep
      # the preceding lookup/create atomic as well so simultaneous starts for
      # the same ownership scope/repository/provider converge on one durable
      # session without allowing another Job or chat to adopt it.
      def find_or_create_runtime_session(chat_session:, owner:, run:, repository:, provider_class:, workspace_path:, name:, config:)
        owner.with_lock do
          existing = runtime_sessions_for(owner)
            .where(repository:, provider_key: provider_class.provider_key, workspace_ref: workspace_path)
            .where.not(state: "stopped").order(created_at: :desc).first
          return [ existing, false ] if existing

          [ RuntimeSession.create!(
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
            ), true ]
        end
      end

      # A provider that declares `worker_requirements` runs its resource on a
      # remote worker through the runtime relay. Pick a connected daemon whose
      # worker satisfies the requirement (keeping the session's current worker
      # when it still qualifies), record the owner on the session, and hand it
      # to the provider as config[:relay_worker_key].
      def assign_relay_worker!(runtime_session, provider_class, repository, config)
        requirement = provider_class.worker_requirements(repository, config)
        return config if requirement.blank?

        daemon = RuntimeRelay.select_worker(requirement, prefer: runtime_session.relay_worker_key)
        unless daemon
          raise RuntimeSessionProviders::ConfigurationError,
            "no connected runtime relay worker satisfies #{requirement.to_json} for #{provider_class.provider_key}; " \
            "start the relay daemon on a matching worker (rake runtime_relay:daemon)"
        end

        # The startup Operation keeps its own bookkeeping in metadata; merge into
        # the fresh row so a stale in-memory copy cannot overwrite it (which
        # would read as the operation being superseded).
        RuntimeRelay.with_worker_resource_lock(daemon.worker_key) do
          runtime_session.reload
          runtime_session.update!(metadata: runtime_session.metadata.merge(RuntimeSession::RELAY_WORKER_METADATA_KEY => daemon.worker_key))
        end
        config.merge(relay_worker_key: daemon.worker_key)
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

      # The fingerprint covers uncommitted and untracked edits that leave
      # `source_revision` (HEAD) unchanged; sessions started before it existed,
      # or trees too large to fingerprint, fall back to the revision.
      def runtime_source_changed?(metadata, source)
        previous_fingerprint = metadata["source_fingerprint"]
        current_fingerprint = source[:source_fingerprint]
        return previous_fingerprint != current_fingerprint if previous_fingerprint.present? && current_fingerprint.present?

        previous_revision = metadata["source_revision"]
        previous_revision.present? && previous_revision != source.fetch(:source_revision)
      end

      def refresh_runtime_source(chat_session, repository, owner)
        return ChatWorkspace.refresh_runtime_source!(chat_session, repository) unless owner.is_a?(Job)

        ChatWorkspace.refresh_runtime_source!(chat_session, repository, ownership_scope: owner)
      end
    end
  end
end
