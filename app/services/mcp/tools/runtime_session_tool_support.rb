module Mcp::Tools
  # Shared helpers for the generic runtime_* MCP tools (DOC-17). These are
  # Coding Mode's entry point onto RuntimeSession/RuntimeControlLease and the
  # registered RuntimeSessionProvider for whichever session a call targets —
  # repository/session resolution, provider dispatch, and JSON payload
  # shaping live here so the individual tool classes stay thin wrappers
  # around one call each.
  module RuntimeSessionToolSupport
    private

    # Runtime Sessions are not a Coding Mode privilege: a planning or coworker
    # chat that attached the repository has the same workspace to run against,
    # and a coworker doing acceptance testing needs a session it can drive
    # rather than a visual-review workflow it can only request.
    def require_coding_mode(chat_session)
      return Mcp::Tools.invalid("Runtime Sessions are not enabled") unless Feature.coding_mode_enabled?
      return Mcp::Tools.invalid("runtime_* tools are not available in Local Mode chats") unless chat_session.runtime_sessions_supported?

      nil
    end

    # Chat runtime tools are also exposed to coworker workflow Runs. Resolve
    # the origin chat contributed to that Run instead of requiring the chat
    # sidecar's direct `:chat_session` context shape.
    def runtime_chat_session_from(server_context)
      chat_session = if server_context.key?(:chat_session)
        server_context.fetch(:chat_session)
      else
        McpToolContext.from_server_context(server_context).chat_session
      end
      return [ nil, Mcp::Tools.invalid("runtime tools require a chat context") ] unless chat_session

      [ chat_session, require_coding_mode(chat_session) ]
    end

    # Runtime visibility and execution ownership are deliberately separate.
    # A background coworker Run keeps its destination chat so an operator can
    # observe and control the Runtime, but every worker-side lookup is scoped
    # to the durable Job. This prevents a delivery chat from becoming an
    # implicit reuse boundary, including across retries and new Workflows.
    def runtime_context_from(server_context)
      run = runtime_run_from(server_context)
      if run
        chat_session = McpToolContext.from_run(run).chat_session
        if run.job.origin == "coworkers"
          return [ nil, nil, Mcp::Tools.invalid("runtime tools require a chat context") ] unless chat_session

          return [ chat_session, run.job, require_coding_mode(chat_session) ]
        end
        return [ chat_session, chat_session, require_coding_mode(chat_session) ] if chat_session
        return [ nil, run, nil ] if run.step&.kind == "visual_review"

        return [ nil, nil, Mcp::Tools.invalid("runtime tools are only available to visual_review workflow runs") ]
      end

      chat_session, guard = runtime_chat_session_from(server_context)
      [ chat_session, chat_session, guard ]
    end

    def runtime_owner_from(server_context)
      _chat_session, owner, guard = runtime_context_from(server_context)
      [ owner, guard ]
    end

    def runtime_run_from(server_context)
      return unless server_context[:run_id].present? || server_context[:run].present?

      Mcp::Tools.run_from_context(server_context)
    end

    def resolve_runtime_repository(chat_session, repository_id: nil, repository_slug: nil)
      if repository_id.present? && repository_slug.present?
        return [ nil, Mcp::Tools.invalid("specify either `repository_id` or `repository_slug`, not both") ]
      end

      repositories = chat_session.attached_repositories.to_a
      current_repository = chat_session.repository
      repositories << current_repository if current_repository && repositories.none? { |repository| repository.id == current_repository.id }
      accessible_ids = Repository.accessible_to(chat_session.user).where(id: repositories.map(&:id)).pluck(:id).to_set
      repositories.select! { |repository| accessible_ids.include?(repository.id) }

      repository = if repository_id.present?
        repositories.find { |candidate| candidate.id == repository_id.to_i }
      elsif repository_slug.present?
        slug = repository_slug.to_s.strip
        unless slug.match?(/\A[^\s\/]+\/[^\s\/]+\z/)
          return [ nil, Mcp::Tools.invalid("`repository_slug` must be an attached repository slug in owner/name form") ]
        end
        repositories.find { |candidate| candidate.slug.casecmp?(slug) }
      elsif repositories.one?
        repositories.first
      elsif repositories.many?
        candidates = repositories.sort_by { |candidate| [ candidate.slug.downcase, candidate.id ] }
          .map { |candidate| "#{candidate.slug} (id: #{candidate.id})" }.join(", ")
        return [ nil, Mcp::Tools.invalid("multiple repositories are attached; specify `repository_id` or `repository_slug`. Candidates: #{candidates}") ]
      end

      unless repository
        message = repository_id.present? || repository_slug.present? ?
          "requested repository is not attached to this chat or is not accessible to the current user" :
          "this chat has no attached repository"
        return [ nil, Mcp::Tools.invalid(message) ]
      end

      [ repository, nil ]
    end

    # Resolves the RuntimeSession a call operates on: an explicit session_id,
    # else the chat's primary active session, else its most recently created
    # active session. Mirrors SyrusBrowser::SessionContext's own
    # provider-scoped default, generalized across providers.
    def resolve_runtime_session(owner, session_id)
      scope = runtime_sessions_for(owner)
      session = if session_id.present?
        scope.find_by(id: session_id)
      else
        candidates = scope.active.order(created_at: :desc).to_a
        RuntimeSessions::LivenessReconciler.reconcile_all!(candidates)
        live_candidates = candidates.select(&:active?)
        live_candidates.find(&:primary?) || live_candidates.first
      end

      unless session
        message = session_id.present? ? "runtime session #{session_id} not found" : "no active runtime session; call runtime_start first"
        return [ nil, Mcp::Tools.invalid(message) ]
      end

      [ session, nil ]
    end

    def runtime_sessions_for(owner)
      scope = owner.runtime_sessions
      owner.is_a?(ChatSession) ? scope.where(job_id: nil) : scope
    end

    def runtime_owner_ref(owner)
      return RuntimeControlLease.run_owner_ref(owner) if owner.is_a?(Run)
      return "job:#{owner.id}" if owner.is_a?(Job)

      "coding_mode_chat:#{owner.id}"
    end

    def provider_instance_for(runtime_session)
      RuntimeSessionProviders.for(runtime_session.provider_key).new
    end

    # Dispatches a plain provider call (no RuntimeSession state transition)
    # and normalizes both configuration and runtime errors into an `invalid`
    # tool response instead of raising out of the sidecar.
    def with_provider_call(runtime_session, kind: "provider_call", commit: nil, lease_mode: nil)
      fence = RuntimeSessions::ResultFence.open(runtime_session, lease_mode: lease_mode)
      admitted = fence.admit
      return stale_session_error(admitted) unless admitted.usable?

      liveness_error = runtime_liveness_error(runtime_session)
      return liveness_error if liveness_error

      provider = provider_instance_for(runtime_session)
      result = yield(provider)
      settled = fence.settle(kind)
      return stale_session_error(settled, discarded: true) unless settled.usable?

      # Side effects (artifact persistence) run only for a result that
      # survived the fence, never for a quarantined late one.
      if runtime_session.run_id && !runtime_session.chat_session_id && %w[snapshot capture_artifact].include?(kind)
        return workflow_snapshot_response(result, commit)
      end

      commit&.call(result)
      Mcp::Tools.success(result)
    rescue RuntimeSessionProviders::ConfigurationError => e
      Mcp::Tools.invalid(e.message)
    rescue StandardError => e
      RuntimeSessions::LivenessReconciler.reconcile!(runtime_session, diagnostic_error: e, use_cache: false)
      Mcp::Tools.invalid("#{e.class}: #{e.message}")
    end

    def workflow_snapshot_response(result, commit)
      snapshot = result.to_h.symbolize_keys
      blocks = Array(snapshot[:content])
      if snapshot[:error]
        detail = blocks.filter_map { |block| block.to_h.symbolize_keys[:text] }.first
        return Mcp::Tools.invalid(snapshot[:message].presence || detail.presence || snapshot[:error].to_s)
      end

      commit&.call(result)
      return Mcp::Tools.success(result) unless snapshot[:inline_image]

      MCP::Tool::Response.new(blocks)
    end

    # One authoritative explanation for a terminal or superseded session. It
    # carries identifiers and the causal failure, never provider output.
    def stale_session_error(verdict, discarded: false)
      message = I18n.t(
        discarded ? "mcp.runtime_operation.result_discarded" : "mcp.runtime_operation.session_not_usable",
        state: verdict.state, reason: verdict.reason,
        operation_id: verdict.operation_id || "none",
        lease_id: verdict.lease_id || "none",
        cause: verdict.last_error.presence || "none recorded"
      )
      Mcp::Tools.invalid(message)
    end

    def runtime_liveness_error(runtime_session)
      liveness = RuntimeSessions::LivenessReconciler.reconcile!(runtime_session)
      if liveness.dead?
        return Mcp::Tools.invalid("runtime session is no longer live: #{runtime_session.reload.last_error}; call runtime_start to recover it")
      end
      if liveness.inconclusive?
        return Mcp::Tools.invalid("could not verify runtime session liveness after #{RuntimeSessions::LivenessReconciler::PROBE_ATTEMPTS} attempts: #{liveness.error.class}: #{liveness.error.message}; retry the action")
      end

      nil
    end

    def normalize_options(options)
      (options || {}).to_h.symbolize_keys
    end

    def runtime_session_payload(session, reconcile_liveness: true)
      RuntimeSessionPresenter.session_payload(session, reconcile_liveness: reconcile_liveness)
    end

    def lease_payload(lease)
      RuntimeSessionPresenter.lease_payload(lease)
    end

    def require_runtime_control(session, mode, owner)
      RuntimeControlLease.require_agent_control!(
        runtime_session: session, mode: mode, owner_ref: runtime_owner_ref(owner)
      )
    end

    def with_lease_attribution(value, lease)
      payload = value.respond_to?(:to_h) ? value.to_h : { result: value }
      payload.merge(control_lease: lease_payload(lease))
    end
  end
end
