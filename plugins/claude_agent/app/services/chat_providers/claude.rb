require "fileutils"
require "json"

module ChatProviders
  class Claude < Syrus::Host::ChatProviderBase
    include Syrus::Host::ChatProvider

    SESSION_ID_PATTERN = /\A[A-Za-z0-9_-]+\z/
    PLANNING_DISALLOWED_TOOLS = %w[
      Write
      Edit
      MultiEdit
      NotebookEdit
      AskUserQuestion
    ].freeze

    # In Coding Mode the agent implements directly — Write/Edit/Bash are
    # intentionally available. Only tools with no legitimate coding use
    # remain blocked.
    CODING_DISALLOWED_TOOLS = %w[
      NotebookEdit
      AskUserQuestion
    ].freeze

    COWORKER_FILE_TOOLS = %w[Read Write Edit MultiEdit Glob Grep NotebookEdit].freeze

    def self.provider_key = "claude"
    def self.display_name = "Claude"
    def self.available? = true

    def self.provider = provider_key

    def self.event_evaluator_transcript(chat_session:, session_id:, messages:)
      Syrus::Host::ChatSessionRehydrator::Claude.new(
        chat_session,
        session_id: session_id,
        messages: messages,
        cwd: Syrus::Host::ChatWorkspace.path_for(chat_session).to_s
      ).call
    end

    def self.invoke_event_evaluator(chat_session:, workspace_path:, prompt:, session_id:, transcript_jsonl:, mcp_config:, timeout:, max_turns:, runner:)
      path = Syrus::Host::ProviderSession.canonical_path_for(home: ENV.fetch("HOME"), cwd: workspace_path, session_id: session_id)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, transcript_jsonl)

      ClaudeInvocation.new(
        workspace_path,
        prompt: prompt,
        oauth_token: chat_session.user.claude_oauth_token,
        log_sink: ->(*) { },
        runner: runner,
        timeout: timeout,
        max_turns: max_turns,
        mcp_config: mcp_config,
        resume_session_id: session_id,
        disallowed_tools: PLANNING_DISALLOWED_TOOLS,
        model: chat_session.chat_model.presence,
        effort_level: chat_session.chat_effort
      ).run
    ensure
      FileUtils.rm_f(path) if path
    end

    def credentials_missing?
      credential(:claude_oauth_token).blank?
    end

    def credentials_missing_message
      "Claude credentials are missing. Add a Claude OAuth token in Credentials, then send another message."
    end

    # Startup noise from a doomed `--resume`: the scary "No conversation found"
    # line, and the immediate error result whose turn count is ZERO. Scoped to
    # turns=0 so a genuine mid-turn failure (turns > 0) is never hidden.
    STALE_RESUME_NOISE = /No conversation found with session ID|subtype=error_during_execution.*turns=0\b/i

    # `claude --resume <id>` HARD-FAILS at startup when the on-disk conversation
    # is gone (worker restart, session expiry, session-file format drift) —
    # is_error with ZERO turns, before the agent runs at all ("No conversation
    # found with session ID: ..."). The turn prompt already carries a compact
    # chat-history fallback for exactly this case (see ChatTurnJob#prompt_for),
    # but a hard resume failure never reaches it. So: detect the stale-resume
    # failure and retry ONCE without --resume — a fresh session stays coherent
    # from the fallback transcript instead of the whole turn dying. Without this,
    # EVERY chat breaks after a worker restart, not just walkthroughs.
    def invoke(workspace_path:, prompt:, log_sink:, mcp_config:, resume_session_id:,
               stop_requested:, process_started:, workload_policy: nil)
      ensure_provider_session_on_disk!(workspace_path: workspace_path, session_id: resume_session_id)

      result = run_invocation(
        workspace_path: workspace_path, prompt: prompt, mcp_config: mcp_config,
        resume_session_id: resume_session_id, stop_requested: stop_requested,
        process_started: process_started,
        # During the resume attempt, swallow the stale-session startup noise so a
        # clean fresh-retry doesn't strand a "No conversation found" error in the
        # thread. Healthy turns never emit these strings, so live streaming is
        # untouched; a genuine mid-turn error (turns > 0) is NOT filtered.
        log_sink: resume_session_id.present? ? filtered_log_sink(log_sink) : log_sink,
        workload_policy: workload_policy
      )

      if resume_session_id.present? && stale_resume_failure?(result)
        log_sink.call(
          "The previous chat session was unavailable, so Syrus is continuing from recent history.",
          kind: "system"
        )
        result = run_invocation(
          # The resume-mode prompt deliberately OMITS the full system prompt (a
          # resumed session already carries it). A fresh session doesn't — so
          # without this it would run with no role / tool / proposal-flow
          # instructions. Prepend the full chat system prompt and a larger
          # DB-backed transcript for the fresh retry.
          workspace_path: workspace_path, prompt: prompt_with_system(recovery_prompt(prompt)), mcp_config: mcp_config,
          resume_session_id: nil, stop_requested: stop_requested,
          process_started: process_started, log_sink: log_sink, workload_policy: workload_policy
        )
      end

      result
    end

    def session_capture(result)
      capture = super
      return nil unless capture
      return capture if capture.transcript_jsonl.present?

      session_id = normalized_session_id(result.session_id)
      return missing_session_capture(result) unless session_id

      path = Syrus::Host::ProviderSession.canonical_path_for(
        home: ENV.fetch("HOME"),
        cwd: Syrus::Host::ChatWorkspace.path_for(chat),
        session_id: session_id
      )

      if File.exist?(path)
        transcript = File.read(path)
        SessionCapture.new(
          provider: provider,
          session_id: result.session_id,
          transcript_jsonl: transcript,
          normalized_messages: normalized_messages_for(
            merge_subagent_transcripts(transcript, home: ENV.fetch("HOME"),
                                                     cwd: Syrus::Host::ChatWorkspace.path_for(chat), session_id: session_id)
          ),
          missing_message: nil
        )
      else
        SessionCapture.new(
          provider: provider,
          session_id: result.session_id,
          transcript_jsonl: nil,
          normalized_messages: [],
          missing_message: "[chat_session] no JSONL at #{path} - session continuation won't be available for this chat"
        )
      end
    end

    private

    def run_invocation(workspace_path:, prompt:, mcp_config:, resume_session_id:,
                       stop_requested:, process_started:, log_sink:, workload_policy:)
      claude_home = Syrus::Host::ChatWorkspace.agent_home_for(chat, provider).to_s
      FileUtils.mkdir_p(claude_home)
      confined_mcp_config = mcp_config
      if File.file?(mcp_config)
        confined_mcp_config = File.join(claude_home, "mcp.json")
        FileUtils.cp(mcp_config, confined_mcp_config)
      end
      ClaudeInvocation.new(
        workspace_path,
        prompt: prompt,
        oauth_token: credential(:claude_oauth_token),
        log_sink: log_sink,
        runner: runner,
        max_turns: nil,
        mcp_config: confined_mcp_config,
        image_paths: image_paths,
        file_paths: file_paths,
        resume_session_id: resume_session_id,
        disallowed_tools: disallowed_tools,
        model: chat.chat_model.presence,
        effort_level: chat.chat_effort,
        env: env.merge("HOME" => claude_home),
        stop_requested: stop_requested,
        process_started: process_started,
        workload_policy: workload_policy
      ).run
    end

    # Prepend the full chat system prompt so the fresh-retry session gets the
    # role / tools / proposal-flow instructions the resume-mode prompt omits.
    def prompt_with_system(prompt)
      system = Syrus::Host::AgentPrompts.chat_system(repository: chat.repository, chat_session: chat)
      "#{system}\n\n---\n\n#{prompt}"
    end

    def recovery_prompt(prompt)
      recovery_context = Syrus::Host::ChatHistoryTranscriptRenderer.resume_recovery(chat_session: chat)
      [ recovery_context, prompt_without_compact_fallback(prompt) ].compact.join("\n\n---\n\n")
    end

    def prompt_without_compact_fallback(prompt)
      prompt.to_s
            .split(/\n\n---\n\n/)
            .reject { |section| section.start_with?("Recent persisted chat context fallback:\n") }
            .join("\n\n---\n\n")
    end

    # A resume that died before the agent produced a single turn — the
    # signature of `claude --resume <gone-session>`. A real turn that errors
    # partway has turns > 0 and is left alone.
    def stale_resume_failure?(result)
      return false unless result

      result.is_error && result.turns.to_i.zero? &&
        result.outcome.to_s == "error_during_execution"
    end

    # Wrap the turn's log sink to drop the stale-resume startup noise while the
    # resume attempt runs, forwarding everything else live and unmodified.
    def filtered_log_sink(log_sink)
      lambda do |*args, **kwargs|
        chunk = args.first
        next if chunk.is_a?(String) && chunk.match?(STALE_RESUME_NOISE)

        log_sink.call(*args, **kwargs)
      end
    end

    def ensure_provider_session_on_disk!(workspace_path:, session_id:)
      return if session_id.blank?

      Syrus::Host::PerformanceLogging.phase("chat_startup.session_restore", chat_session_id: chat.id, capture_host_pressure: true) do
        path = Syrus::Host::ProviderSession.canonical_path_for(
          home: ENV.fetch("HOME"),
          cwd: workspace_path,
          session_id: session_id
        )
        next if File.exist?(path) && !Syrus::Host::ChatContextCompactor.enabled_for?(chat)
        next unless chat.messages.exists?

        jsonl = Syrus::Host::ChatSessionRehydrator::Claude.new(chat, session_id: session_id, cwd: workspace_path.to_s).call
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, jsonl)
      end
    rescue SystemCallError => e
      Rails.logger.warn("[ChatProviders::Claude] unable to rehydrate Claude session #{session_id}: #{e.class}: #{e.message}")
    end

    def disallowed_tools
      if (capabilities = coworker_capabilities)
        # Coworkers mutate their home through the path-jailed MCP tools. Native
        # file tools bypass protected-path confirmation and are never needed.
        denied = [ "AskUserQuestion", *COWORKER_FILE_TOOLS ]
        denied << "Bash" unless capabilities.include?("workspace.shell")
        return denied.uniq
      end

      return CODING_DISALLOWED_TOOLS if Syrus::Host::Feature.coding_mode_enabled? && chat.coding?

      PLANNING_DISALLOWED_TOOLS
    end

    def normalized_session_id(session_id)
      normalized = session_id.to_s
      return unless normalized.match?(SESSION_ID_PATTERN)

      normalized
    end

    def missing_session_capture(result)
      SessionCapture.new(
        provider: provider,
        session_id: result.session_id,
        transcript_jsonl: nil,
        normalized_messages: [],
        missing_message: "[chat_session] invalid Claude session id - " \
                         "session continuation won't be available for this chat"
      )
    end

    # Claude Code (SDK/headless mode, which is how Syrus always invokes it)
    # does NOT interleave subagent (Task/Agent tool) turns into the main
    # session transcript -- they're written to sibling
    # `<session>/subagents/agent-<id>.jsonl` files, each paired with an
    # `agent-<id>.meta.json` that carries the spawning tool_use id
    # (`toolUseId`). Merge those lines back into a single chronological
    # JSONL stream, stamping each with `parentToolUseId`, so
    # ClaudeTranscript can tag sidechain events instead of losing them
    # entirely (the main transcript alone has no trace of subagent activity).
    def merge_subagent_transcripts(transcript, home:, cwd:, session_id:)
      dir = Syrus::Host::ProviderSession.canonical_subagents_dir_for(home: home, cwd: cwd, session_id: session_id)
      return transcript unless Dir.exist?(dir)

      subagent_lines = Dir.glob(File.join(dir, "**", "agent-*.jsonl")).flat_map do |agent_path|
        tagged_subagent_lines(agent_path)
      end
      return transcript if subagent_lines.empty?

      all_lines = transcript.each_line.map(&:chomp).reject(&:blank?) + subagent_lines
      # `sort_by` isn't stable, so pair each line with its original index as
      # a tiebreaker -- otherwise lines sharing a timestamp (millisecond
      # resolution, so more common than it sounds) could interleave
      # nondeterministically between runs.
      all_lines.each_with_index.sort_by { |line, index| [ parsed_timestamp(line), index ] }.map(&:first).join("\n")
    end

    def tagged_subagent_lines(agent_path)
      meta_path = agent_path.sub(/\.jsonl\z/, ".meta.json")
      tool_use_id = begin
        JSON.parse(File.read(meta_path))["toolUseId"] if File.exist?(meta_path)
      rescue JSON::ParserError
        nil
      end

      File.readlines(agent_path).filter_map do |raw_line|
        raw_line = raw_line.strip
        next if raw_line.blank?

        parsed = JSON.parse(raw_line)
        next unless parsed.is_a?(Hash)

        parsed["parentToolUseId"] = tool_use_id
        parsed.to_json
      rescue JSON::ParserError
        nil
      end
    end

    def parsed_timestamp(line)
      JSON.parse(line)["timestamp"].to_s
    rescue JSON::ParserError
      ""
    end
  end
end
