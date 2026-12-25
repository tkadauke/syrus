require "fileutils"
require "json"
require "securerandom"
require "set"

class MuseInvocation
  DEFAULT_TIMEOUT_SECONDS = Syrus::Host::AgentRuntime.default_timeout_seconds
  DEFAULT_TRANSCRIPT_POLICY = :redacted_export
  TRANSCRIPT_POLICIES = %i[redacted_export raw_export exec_jsonl].freeze
  STARTUP_ERROR_MAX_BYTES = 4.kilobytes
  CONTEXT_EXHAUSTED_OUTCOME = "context_exhausted".freeze
  # Muse never started (the executable or a path it needs is missing). Typed
  # apart from process_failed, a started process that exited non-zero, because
  # a retry on the same worker fails the same way and must not be scheduled
  # as a transient provider failure.
  START_FAILED_OUTCOME = "process_start_failed".freeze
  SESSION_NOT_FOUND_OUTCOME = "session_not_found".freeze
  # The catalog model Muse Code runs when none is chosen. Syrus passes it
  # explicitly with --model so the model recorded for a Run (and pinned in
  # review evidence) is the one that actually ran, not whatever a CLI
  # upgrade later makes the default.
  DEFAULT_MODEL = "muse-wonder-1.0".freeze

  def self.configured_model
    ENV["SYRUS_MUSE_MODEL"].to_s.strip.presence || DEFAULT_MODEL
  end
  # Exact Muse error_type / code values -> Syrus outcome.
  FAILURE_OUTCOMES = {
    "quota_exhausted" => Syrus::Host::ProviderUsageLimit::OUTCOME,
    "model_quota_exhausted" => Syrus::Host::ProviderUsageLimit::OUTCOME,
    "usage_limit_exceeded" => Syrus::Host::ProviderUsageLimit::OUTCOME,
    "billing_error" => Syrus::Host::ProviderUsageLimit::OUTCOME,
    "insufficient_credits" => Syrus::Host::ProviderUsageLimit::OUTCOME,
    "authentication_error" => Syrus::Host::ProviderAuthFailure::OUTCOME,
    "unauthorized" => Syrus::Host::ProviderAuthFailure::OUTCOME,
    "invalid_api_key" => Syrus::Host::ProviderAuthFailure::OUTCOME,
    "credentials_missing" => Syrus::Host::ProviderAuthFailure::OUTCOME,
    "model_not_found" => Syrus::Host::ProviderModelUnsupported::OUTCOME,
    "unsupported_model" => Syrus::Host::ProviderModelUnsupported::OUTCOME,
    "model_not_supported" => Syrus::Host::ProviderModelUnsupported::OUTCOME,
    "context_length_exceeded" => CONTEXT_EXHAUSTED_OUTCOME,
    "context_window_exceeded" => CONTEXT_EXHAUSTED_OUTCOME,
    "prompt_too_long" => CONTEXT_EXHAUSTED_OUTCOME,
    "session_not_found" => SESSION_NOT_FOUND_OUTCOME,
    "unknown_session" => SESSION_NOT_FOUND_OUTCOME
  }.freeze
  # The image pins the launcher with MUSE_NO_AUTO_UPDATE (see Dockerfile), but
  # Syrus::Host::AgentRuntime.forwarded_env_keys does not carry it, so every scrubbed invocation
  # would otherwise re-enable the launcher's update check -- which stalls startup
  # and fails writing its timestamp into the read-only /opt/muse/bin.
  LAUNCHER_ENV = { "MUSE_NO_AUTO_UPDATE" => "1" }.freeze
  # Muse Code's settings.json requires a top-level schema_version and, per
  # server, the documented stdio shape (transport/command/args/env) plus
  # mode -- confirmed against the installed `muse` binary's
  # `SessionMcpServerConfig`/`SessionMcpServerMode` wire schema
  # (`muse schema generate-json-schema`). The config key is camelCase
  # `mcpServers`, matching the MSP `session/start` extension object.
  # "required" makes Muse hard-fail startup instead of silently dropping the
  # sidecar when it can't connect; chat-only deferred sidecars opt into
  # "optional" because Muse defaults omitted mode back to required.
  SETTINGS_SCHEMA_VERSION = 1
  REQUIRED_SERVER_MODE = "required"
  OPTIONAL_SERVER_MODE = "optional"
  MUSE_RULES_CONTEXT_LIMIT_BYTES = 65_536
  MUSE_RULES_CONTEXT_OUTCOME = "muse_rules_context_too_large".freeze
  SESSION_LOG_DISCOVERY_INTERVAL_SECONDS = 5
  # A plain file-name segment: starts with a letter or digit, so "." and ".."
  # (which climb a directory) never match. Same rule as the Codex and agy
  # adapters.
  SESSION_ID_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,200}\z/

  def initialize(workspace_path, prompt:, api_key:,
                 log_sink: ->(*, **) { },
                 runner: nil,
                 timeout: DEFAULT_TIMEOUT_SECONDS,
                 session_id: nil,
                 model: nil,
                 reasoning_effort: nil,
                 max_model_steps: nil,
                 transcript_policy: DEFAULT_TRANSCRIPT_POLICY,
                 transcript_dir: nil,
                 muse_home: nil,
                 mcp_server: nil,
                 required_mcp_tools: nil,
                 env: nil,
                 stop_requested: -> { false },
                 process_started: ->(_process) { },
                 workload_policy: nil)
    @workspace_path = workspace_path.to_s
    @prompt = prompt.to_s
    @api_key = api_key.to_s
    @log_sink = log_sink
    @runner = runner || method(:default_runner)
    @timeout = timeout
    @session_id = session_id.presence || SecureRandom.uuid
    @model = model.to_s.strip.presence
    @reasoning_effort = reasoning_effort.to_s.strip.presence
    @max_model_steps = max_model_steps
    @transcript_policy = normalize_transcript_policy(transcript_policy)
    @transcript_dir = transcript_dir&.to_s
    @muse_home = muse_home&.to_s
    @mcp_server = mcp_server
    @required_mcp_tools = Array(required_mcp_tools).compact_blank.map(&:to_s)
    @env = env || {}
    @stop_requested = stop_requested
    @process_started = process_started
    @workload_policy = workload_policy
  end

  attr_reader :session_id

  def run
    @runner.call(
      workspace_path: @workspace_path,
      prompt: @prompt,
      api_key: @api_key,
      log_sink: @log_sink,
      timeout: @timeout,
      session_id: @session_id,
      model: @model,
      reasoning_effort: @reasoning_effort,
      max_model_steps: @max_model_steps,
      transcript_policy: @transcript_policy,
      transcript_dir: @transcript_dir,
      env: @env,
      stop_requested: @stop_requested,
      process_started: @process_started,
      **(@workload_policy ? { workload_policy: @workload_policy } : {})
    )
  end

  private

  def default_runner(workspace_path:, prompt:, api_key:, log_sink:, timeout:,
                     session_id:, model: nil, reasoning_effort: nil, max_model_steps: nil,
                     transcript_policy: DEFAULT_TRANSCRIPT_POLICY, transcript_dir: nil,
                     env: nil,
                     stop_requested: -> { false }, process_started: ->(_process) { }, workload_policy: nil)
    exec_jsonl = +""
    metadata = default_metadata(session_id)
    @metadata = metadata
    @required_mcp_failed = false
    @required_mcp_failure_logged = false

    # The prompt lives inside the Muse home so a confined run can read it
    # through the home mount. The home is per Job or chat and nothing else
    # creates it, so a first run used to fail here with ENOENT before Muse
    # ever started.
    FileUtils.mkdir_p(@muse_home) if @muse_home.present?
    Dir.mktmpdir(".syrus-muse-invocation-", @muse_home.presence || Dir.tmpdir) do |tmpdir|
      prompt_path = File.join(tmpdir, "prompt.txt")
      File.write(prompt_path, prompt)
      write_muse_settings!(muse_home: @muse_home, mcp_server: @mcp_server, log_sink: log_sink)
      runner_result = with_muse_rules_context_fit(workspace_path, log_sink) do
        Syrus::Host::ProcessRunner.new(
          env: muse_env(workspace_path, muse_home: @muse_home).merge(env || {}),
          command: muse_exec_command(
            workspace_path: workspace_path,
            prompt_path: prompt_path,
            session_id: session_id,
            model: model,
            reasoning_effort: reasoning_effort,
            max_model_steps: max_model_steps
          ),
          stdin_data: api_key,
          mounts: Syrus::Host::ProcessRunner.agent_mounts(workspace_path, @muse_home),
          network: "agent",
          timeout: timeout,
          silent_timeout: Syrus::Host::AgentRuntime.silent_timeout_seconds,
          activity_probe: muse_session_activity_probe(session_id),
          kind: "agent",
          run: current_run,
          workflow: current_run&.workflow,
          chat_session: current_chat_session,
          agent: current_agent,
          stop_requested: -> { stop_requested.call || @required_mcp_failed },
          on_spawned_process: process_started,
          workload_policy: workload_policy,
          max_output_line_bytes: Syrus::Host::AgentRuntime.max_event_bytes,
          on_output_line_too_long: Syrus::Host::AgentRuntime.oversized_event_handler("Muse"),
          on_output_line: ->(line) do
            exec_jsonl << line
            exec_jsonl << "\n" unless line.end_with?("\n")
            metadata[:saw_structured_event] ||= structured_event?(line)
            metadata[:saw_terminal_event] ||= terminal_event?(line)
            update = process_event(line, log_sink)
            metadata.merge!(update.compact) if update
          end
        ).run
      end

      apply_missing_terminal_failure!(metadata, runner_result) if metadata[:outcome].blank?
      apply_required_mcp_failure!(metadata, log_sink)
      cleanup_timeout = cleanup_timeout?(metadata, runner_result)
      transcript = capture_transcript(
        workspace_path: workspace_path,
        session_id: session_id,
        policy: transcript_policy,
        transcript_dir: transcript_dir || tmpdir,
        exec_jsonl: exec_jsonl,
        log_sink: log_sink,
        stop_requested: -> { stop_requested.call || @required_mcp_failed }
      )
      transcript[:jsonl] = failure_transcript_jsonl(
        transcript_jsonl: metadata[:saw_structured_event] ? transcript[:jsonl] : nil,
        primary_detail: metadata[:final_text],
        outcome: metadata[:outcome],
        session_id: metadata[:session_id],
        export_failure: transcript[:export_failure]
      ) if metadata[:is_error] && !metadata[:saw_terminal_event]

      Syrus::Host::InvocationResult.new(
        turns: metadata[:turns],
        exit_status: cleanup_timeout ? 0 : runner_result.exit_status,
        timed_out: !cleanup_timeout && (runner_result.timed_out || runner_result.silent_timed_out),
        is_error: metadata[:is_error],
        outcome: metadata[:outcome],
        final_text: metadata[:final_text],
        session_id: metadata[:session_id],
        transcript_path: transcript[:path],
        transcript_jsonl: transcript[:jsonl],
        input_tokens: metadata[:input_tokens],
        output_tokens: metadata[:output_tokens],
        cache_creation_input_tokens: metadata[:cache_creation_input_tokens],
        cache_read_input_tokens: metadata[:cache_read_input_tokens],
        process_outcome: process_outcome(runner_result),
        spawned_process_id: runner_result.spawned_process_id,
        silent_timed_out: !cleanup_timeout && runner_result.silent_timed_out,
        stopped: runner_result.stopped,
        operator_killed: runner_result.operator_killed,
        aliveness_failed: runner_result.aliveness_failed
      )
    end
  rescue Errno::ENOENT => e
    process_start_failure(e)
  end

  def default_metadata(session_id)
    {
      turns: nil,
      is_error: false,
      outcome: nil,
      final_text: nil,
      session_id: session_id,
      input_tokens: nil,
      output_tokens: nil,
      cache_creation_input_tokens: nil,
      cache_read_input_tokens: nil,
      startup_output: nil,
      saw_structured_event: false,
      saw_terminal_event: false
    }
  end

  def terminal_event?(line)
    event = JSON.parse(line.strip)
    return false unless event.is_a?(Hash)

    (event["payload_type"].presence || event["type"].presence).in?(
      [ "run.terminal.completed", "run.terminal.failed", "run.terminal.error" ]
    )
  rescue JSON::ParserError
    false
  end

  def structured_event?(line)
    JSON.parse(line.strip).is_a?(Hash)
  rescue JSON::ParserError
    false
  end

  def muse_env(workspace_path, muse_home: nil)
    env = Syrus::Host::ProcessRunner.forwarded_env(
      Syrus::Host::AgentRuntime.forwarded_env_keys,
      extra: LAUNCHER_ENV.merge(Syrus::Host::WorkspaceDependencyEnv.for(workspace_path))
    )
    if muse_home.present?
      env["HOME"] = muse_home
      env["XDG_CONFIG_HOME"] = File.join(muse_home, ".config")
    end
    env
  end

  def write_muse_settings!(muse_home:, mcp_server:, log_sink:)
    return if muse_home.blank? || mcp_server.blank?

    config_dir = File.join(muse_home, ".config", "muse")
    FileUtils.mkdir_p(config_dir)
    settings_path = File.join(config_dir, "settings.json")
    settings = read_existing_muse_settings(settings_path)
    settings["schema_version"] = SETTINGS_SCHEMA_VERSION
    settings.delete("mcp_servers")
    # Replace the server set rather than union it with whatever the previous
    # run left behind. Unlike Claude and Codex, which get a fresh tempfile per
    # run, Muse's settings.json persists in its home, so merging accumulated
    # servers across runs: an evaluator run contributes
    # `syrus-chat-evaluator-sidecar`, and every ordinary turn afterwards
    # inherited it. That server spawns the sidecar directly rather than through
    # the secret-free proxy, so it cannot boot under the scrubbed agent
    # environment, and Muse fails the whole run when a required server fails to
    # start. Each caller already passes the complete set of servers for its own
    # run, so this is the authoritative value.
    settings["mcpServers"] = normalized_mcp_servers(mcp_server)
    File.write(settings_path, JSON.pretty_generate(settings))
    log_sink.call(
      "[mcp_config] server=syrus-mcp-sidecar config=#{settings_path}",
      kind: "system"
    )
  end

  def read_existing_muse_settings(settings_path)
    return {} unless File.exist?(settings_path)

    parsed = JSON.parse(File.read(settings_path))
    parsed.is_a?(Hash) ? parsed : {}
  rescue JSON::ParserError
    {}
  end

  # Normalizes into Muse's documented per-server stdio shape regardless of
  # what the caller supplied (agent_providers/muse.rb's mcp_server only sets
  # command/args/env), so schema_version/transport/enabled/mode are always
  # present without requiring every caller to know Muse's exact contract.
  def normalized_mcp_servers(mcp_server)
    mcp_server.transform_values do |server|
      server = server.stringify_keys
      {
        "transport" => "stdio",
        "command" => server["command"],
        "args" => Array(server["args"]),
        "env" => Syrus::Host::AgentSidecarEnvironment.filter_for_agent_config(server),
        "mode" => mcp_server_mode(server)
      }
    end
  end

  def mcp_server_mode(server)
    server["required"] == false ? OPTIONAL_SERVER_MODE : REQUIRED_SERVER_MODE
  end

  def with_muse_rules_context_fit(workspace_path, log_sink)
    rules_path = File.join(workspace_path, "AGENTS.md")
    return yield unless File.exist?(rules_path) || File.symlink?(rules_path)

    rules_size = File.size(rules_path)
    return yield if rules_size <= MUSE_RULES_CONTEXT_LIMIT_BYTES

    original = muse_rules_original_state(rules_path)
    temporary_rules = truncated_muse_rules(File.binread(rules_path), original: rules_size)

    log_sink.call(
      "[muse rules] AGENTS.md is #{rules_size} bytes, which exceeds Muse's " \
        "#{MUSE_RULES_CONTEXT_LIMIT_BYTES}-byte startup context limit; using a temporary " \
        "truncated rules file for this invocation and restoring the checkout afterward.",
      kind: "system"
    )

    FileUtils.rm_f(rules_path)
    File.binwrite(rules_path, temporary_rules)
    yield
  ensure
    restore_muse_rules!(rules_path, original) if original
  end

  def muse_rules_original_state(rules_path)
    if File.symlink?(rules_path)
      { type: :symlink, target: File.readlink(rules_path) }
    else
      { type: :file, content: File.binread(rules_path) }
    end
  end

  def truncated_muse_rules(content, original:)
    notice = "\n\n[Muse note: AGENTS.md was #{original} bytes, exceeding Muse's " \
      "#{MUSE_RULES_CONTEXT_LIMIT_BYTES}-byte startup rules limit. Syrus provided this " \
      "temporary prefix-only copy for Muse; consult CLAUDE.md from the workspace when " \
      "you need details beyond this truncated guide.]\n"
    budget = [ MUSE_RULES_CONTEXT_LIMIT_BYTES - notice.bytesize, 0 ].max
    loop do
      snippet = content.byteslice(0, budget).to_s
      rules = "#{snippet.force_encoding(Encoding::UTF_8).scrub}#{notice}"
      return rules if rules.bytesize <= MUSE_RULES_CONTEXT_LIMIT_BYTES

      budget -= rules.bytesize - MUSE_RULES_CONTEXT_LIMIT_BYTES
    end
  end

  def restore_muse_rules!(rules_path, original)
    FileUtils.rm_f(rules_path)
    case original[:type]
    when :symlink
      File.symlink(original[:target], rules_path)
    when :file
      File.binwrite(rules_path, original[:content])
    end
  end

  def required_mcp_state(metadata)
    metadata[:required_mcp_state] ||= { servers: [], tools: Set.new, called: Set.new, saw_inventory: false }
  end

  def muse_exec_command(workspace_path:, prompt_path:, session_id:, model:, reasoning_effort:, max_model_steps:)
    [
      "muse", "exec",
      "--json",
      "--provider", "meta",
      "--workspace", workspace_path,
      "--approval-mode", "never",
      "--disable-approval",
      # Without this Muse treats the clone as untrusted and silently drops the
      # three things the run depends on most:
      #
      #   rules file at <workspace>/AGENTS.md exists, but the workspace is
      #   untrusted, so it is skipped for this session
      #   .claude: project-skills-untrusted: project skills skipped
      #   Agent delegation: auto unavailable: workspace is untrusted
      #
      # AGENTS.md is a symlink to CLAUDE.md, so an untrusted run is an agent
      # working on the repo without the repo's guide, without its .claude/skills,
      # and unable to delegate -- degraded in a way that produces worse work
      # rather than an error, which is why it went unnoticed.
      #
      # This loads the workspace's rules and skills. Workflow runs are
      # headless, so approval prompts are disabled explicitly while Syrus's
      # per-run sidecar policy remains the authorization boundary.
      "--trust-workspace",
      # Muse's nested bubblewrap sandbox cannot run inside the worker
      # container ("bwrap: Failed to make / slave: Permission denied"). Syrus
      # already isolates agents with per-run workspaces and worker containers,
      # matching the trust posture of Claude/Codex dangerous-mode invocations.
      "--disable-sandbox",
      "--user-input-auto-resolve",
      "--session-id", session_id,
      "--prompt-file", prompt_path,
      "--api-key-stdin",
      *optional_flag("--model", model),
      *optional_flag("--reasoning-effort", reasoning_effort),
      *positive_integer_flag("--max-model-steps", max_model_steps)
    ]
  end

  def optional_flag(name, value)
    return [] if value.blank?

    [ name, value.to_s ]
  end

  def positive_integer_flag(name, value)
    value = value.to_i if value.respond_to?(:to_i)
    return [] unless value.respond_to?(:positive?) && value.positive?

    [ name, value.to_s ]
  end

  def process_event(line, log_sink)
    event = JSON.parse(line.strip)
    return malformed_startup_output(line, log_sink) unless event.is_a?(Hash)

    payload_type = event["payload_type"].presence || event["type"].presence
    payload = event["payload"].is_a?(Hash) ? event["payload"] : {}

    case payload_type
    when "mcp.init", "mcp.tools", "tools.available", "tool.inventory"
      process_mcp_inventory(payload, log_sink)
    when "tool.call", "tool_call", "tool.use", "mcp.tool_call", "mcp.tool.call", "msp.tool_call", "msp.tool.call"
      process_tool_call(payload, log_sink)
    when "task.lifecycle.side_effect_intent"
      process_side_effect_intent(payload, log_sink)
    when "assistant_tool_calls_committed"
      process_tool_batch_calls(payload, log_sink)
    when /\Atool_batch\.effect\./
      process_tool_batch_effects(payload, log_sink)
    when "tool_result_batch_committed"
      process_tool_batch_results(payload, log_sink)
    when "tool.result", "tool_result", "tool.output", "mcp.tool_result", "mcp.tool.result", "msp.tool_result", "msp.tool.result"
      process_tool_result(payload, log_sink)
    when "session.created", "run.session.created", "run.started"
      session = payload["session_id"].presence || payload["session"].presence
      session ? { session_id: session } : nil
    when "turn.input.user"
      nil
    when "run.output.delta", "run.output.text", "assistant.message", "assistant.text", "message.assistant"
      text = payload_text(payload)
      log_sink.call(text, kind: "assistant_text") if text.present?
      text.present? ? { final_text: text } : nil
    when "task.lifecycle.failed"
      detail = diagnostic_event_detail(payload, fallback: "Muse task lifecycle failed.")
      log_sink.call("[muse diagnostic] #{detail}", kind: "system")
      nil
    when "run.terminal.completed"
      log_terminal_result(payload, log_sink)
      {
        turns: payload["turns"] || payload["num_turns"],
        is_error: false,
        outcome: payload["outcome"].presence || payload["status"].presence || "success",
        final_text: payload_text(payload),
        session_id: payload["session_id"]
      }.merge(usage_updates(payload))
    when "run.terminal.failed", "run.terminal.error"
      detail = sanitized_event_detail(payload, fallback: "Muse run failed.")
      log_sink.call("[muse error] #{detail}", kind: "system")
      classified_failure(detail, payload: payload)
    else
      nil
    end
  rescue JSON::ParserError
    malformed_startup_output(line, log_sink)
  end

  def process_mcp_inventory(payload, log_sink)
    state = required_mcp_state(@metadata ||= {})
    tools = Array(payload["tools"] || payload["available_tools"] || payload["tool_names"]).filter_map do |tool|
      tool.is_a?(Hash) ? qualified_tool_name(tool, tool["name"].presence || tool["tool"].presence || tool["tool_name"].presence) : tool.to_s.presence
    end
    servers = Array(payload["servers"] || payload["mcp_servers"]).filter_map do |server|
      next unless server.is_a?(Hash)

      { "name" => server["name"].to_s, "status" => server["status"].to_s.presence || "unknown" }
    end
    state[:saw_inventory] = true
    state[:tools].merge(tools)
    state[:servers] = servers if servers.present?
    log_sink.call(
      "[mcp_tools_init] count=#{tools.count { |tool| mcp_tool_name?(tool) }} required=#{@required_mcp_tools.join(',')} tools=#{tools.select { |tool| mcp_tool_name?(tool) }.join(',')}",
      kind: "system"
    )
    log_sink.call(
      "[mcp_servers] #{servers.map { |s| "#{s['name']}=#{s['status']}" }.join(', ')}",
      kind: "system",
      mcp_servers: servers
    ) if servers.present?
    required_mcp_tools_update(log_sink)
  end

  def process_tool_call(payload, log_sink)
    name = payload["name"].presence || payload["tool"].presence || payload["tool_name"].presence
    name = qualified_tool_name(payload, name)
    required_mcp_state(@metadata ||= {})[:called] << name if name.present?
    log_sink.call(
      Syrus::Host::AgentEventAbbreviator.tool_use(name, tool_input(payload), path_roots: [ @workspace_path ]),
      kind: "tool_call",
      tool_name: name,
      tool_input: tool_input(payload),
      tool_use_id: tool_id(payload)
    ) if name.present?
    required_mcp_tools_update(log_sink)
  end

  def process_side_effect_intent(payload, log_sink)
    event = payload["event"].is_a?(Hash) ? payload["event"] : {}
    operation = event["operation"].to_s
    return unless operation.start_with?("tool:")

    tool_name = operation.delete_prefix("tool:")
    tool_call_payload = payload.merge(
      "tool_name" => tool_name,
      "call_id" => event["idempotency_key"].to_s.delete_prefix("tool:").presence,
      "input" => tool_call_arguments(event["input"], event["arguments"], event["args"], payload["input"], payload["arguments"], payload["args"])
    )
    process_tool_call(tool_call_payload, log_sink)
  end

  def process_tool_batch_effects(payload, log_sink)
    tool_batch_effects(payload).each do |effect|
      tool_name = tool_record_name(effect)
      next if tool_name.blank?

      process_tool_call(
        payload.merge(
          "tool_name" => tool_name,
          "call_id" => tool_record_id(effect),
          "input" => tool_record_input(effect, payload)
        ),
        log_sink
      )
    end
    nil
  end

  def process_tool_batch_calls(payload, log_sink)
    process_tool_batch_effects(payload, log_sink)
  end

  def process_tool_batch_results(payload, log_sink)
    tool_batch_effects(payload).each do |effect|
      process_tool_result(
        payload.merge(
          "tool_name" => tool_record_name(effect),
          "call_id" => tool_record_id(effect),
          "content" => tool_record_result(effect, payload),
          "is_error" => effect["is_error"] == true || effect["error"].present? || effect["status"].to_s == "error"
        ),
        log_sink
      )
    end
    nil
  end

  def process_tool_result(payload, log_sink)
    name = payload["name"].presence || payload["tool"].presence || payload["tool_name"].presence
    name ||= payload.dig("correlation_facts", "tool_name") if payload["correlation_facts"].is_a?(Hash)
    name = qualified_tool_name(payload, name)
    log_sink.call(
      Syrus::Host::AgentEventAbbreviator.tool_result(tool_result_content(payload), error: payload_error?(payload)),
      kind: "tool_result",
      tool_name: name,
      tool_result_content: tool_result_content(payload),
      tool_result_error: payload_error?(payload),
      tool_use_id: tool_id(payload)
    )
    nil
  end

  def required_mcp_tools_update(log_sink)
    return if @required_mcp_tools.empty?

    state = required_mcp_state(@metadata ||= {})
    return if required_tools_satisfied?(state[:tools]) || required_tools_satisfied?(state[:called])

    missing_tools = @required_mcp_tools.reject { |tool| mcp_tool_matches?(state[:tools], tool) || mcp_tool_matches?(state[:called], tool) }
    sidecar = state[:servers].find { |server| server["name"] == "syrus-mcp-sidecar" }
    status = sidecar&.fetch("status", nil).presence || (state[:saw_inventory] ? "missing" : nil)
    if state[:saw_inventory] && missing_tools.present?
      log_required_mcp_failure!(
        "[mcp_required] syrus-mcp-sidecar=#{status || 'missing'}; required tools missing from Muse tool inventory: #{missing_tools.join(', ')}",
        log_sink
      )
      return required_mcp_failure_update
    end

    return if status.nil? || status == "connected" || status == "pending"

    log_required_mcp_failure!(
      "[mcp_required] syrus-mcp-sidecar=#{status}; required tools unavailable: #{@required_mcp_tools.join(', ')}",
      log_sink
    )
    required_mcp_failure_update
  end

  def apply_required_mcp_failure!(metadata, log_sink)
    return if @required_mcp_tools.empty?
    state = required_mcp_state(metadata)
    return if required_tools_satisfied?(state[:tools]) || required_tools_satisfied?(state[:called])

    if metadata[:required_mcp_failed]
      metadata.merge!(required_mcp_failure_update)
      return
    end

    missing = @required_mcp_tools.reject { |tool| mcp_tool_matches?(state[:tools], tool) || mcp_tool_matches?(state[:called], tool) }
    status = state[:servers].find { |server| server["name"] == "syrus-mcp-sidecar" }&.fetch("status", nil).presence || "missing"
    detail = if state[:saw_inventory]
      "required tools missing from Muse tool inventory: #{missing.join(', ')}"
    else
      "required tools unavailable: #{missing.join(', ')}"
    end
    log_required_mcp_failure!("[mcp_required] syrus-mcp-sidecar=#{status}; #{detail}", log_sink)
    metadata.merge!(required_mcp_failure_update)
  end

  def log_required_mcp_failure!(message, log_sink)
    @required_mcp_failed = true
    return if @required_mcp_failure_logged

    log_sink.call(message, kind: "system")
    @required_mcp_failure_logged = true
  end

  def required_mcp_failure_update
    {
      required_mcp_failed: true,
      is_error: true,
      outcome: "mcp_sidecar_failed",
      final_text: nil
    }
  end

  def required_tools_satisfied?(tools)
    @required_mcp_tools.all? { |tool| mcp_tool_matches?(tools, tool) }
  end

  def mcp_tool_matches?(available_tools, required_tool)
    Array(available_tools).any? do |name|
      name.to_s == required_tool ||
        name.to_s.end_with?("__#{required_tool}") ||
        name.to_s.end_with?(".#{required_tool}")
    end
  end

  def mcp_tool_name?(tool_name)
    name = tool_name.to_s
    name.start_with?("mcp__") || name.include?(".")
  end

  def qualified_tool_name(payload, name)
    server = payload["server"].presence || payload["server_name"].presence
    tool = name.to_s
    return nil if tool.blank?
    return tool if server.blank? || tool.start_with?("mcp__") || tool.include?(".")

    "#{server}.#{tool}"
  end

  def malformed_startup_output(line, log_sink)
    detail = sanitize(line.chomp)
    log_sink.call(detail) if detail.present?
    detail.present? ? { startup_output: detail } : nil
  end

  def payload_text(payload)
    value = payload["delta"].presence ||
      payload["final_text"].presence ||
      payload["result"].presence ||
      payload["text"].presence ||
      payload["message"].presence ||
      payload["output"].presence ||
      payload["content"].presence

    return value if value.is_a?(String)
    return value.map { |part| content_text(part) }.compact_blank.join("\n") if value.is_a?(Array)

    value.to_json if value.is_a?(Hash)
  end

  def content_text(part)
    return part if part.is_a?(String)
    return unless part.is_a?(Hash)

    part["text"].presence || part["content"].presence || part["delta"].presence
  end

  def tool_input(payload)
    tool_call_arguments(payload["input"], payload["arguments"], payload["args"])
  end

  # Muse's model-authored tool arguments travel under different keys
  # depending on the event shape: "input"/"arguments" for most tool events,
  # but side_effect_intent events and tool-batch effect records carry them
  # as "args" instead (per Muse's own MSP wire schema, where a `toolCall`
  # item's arguments live in an "args" field regardless of whether the call
  # is a native tool like `bash`/`read_file` or routed through an MCP
  # server). Every call site needs all three keys checked, or the argument
  # summary renders "No arguments" even though the call clearly had them.
  def tool_call_arguments(*candidates)
    value = candidates.find(&:present?)
    return {} if value.blank?
    return JSON.parse(value) if value.is_a?(String) && value.strip.start_with?("{")

    value
  rescue JSON::ParserError
    value
  end

  def tool_id(payload)
    payload["id"] || payload["tool_use_id"] || payload["call_id"] || payload["invocation_id"]
  end

  def tool_batch_effects(payload)
    candidates = [
      payload["record"],
      payload["records"],
      payload["effect"],
      payload["event"],
      payload["effects"],
      payload["events"],
      payload["tool_calls"],
      payload["tool_results"],
      payload["tool_effects"],
      payload.dig("tool_batch", "effects")
    ].flatten.compact
    candidates.select { |candidate| candidate.is_a?(Hash) }
  end

  def tool_record_name(record)
    operation = record["operation"].to_s
    return operation.delete_prefix("tool:") if operation.start_with?("tool:")

    record["tool_name"].presence || record["name"].presence || record["tool"].presence
  end

  def tool_record_id(record)
    record["idempotency_key"].to_s.delete_prefix("tool:").presence ||
      record["call_id"].presence ||
      record["tool_use_id"].presence ||
      record["id"].presence ||
      record["invocation_id"].presence
  end

  def tool_record_input(record, payload)
    tool_call_arguments(record["input"], record["arguments"], record["args"], payload["input"], payload["arguments"], payload["args"])
  end

  def tool_record_result(record, payload)
    record["content"] || record["result"] || record["output"] || record["data"] || record["text"] ||
      payload["content"] || payload["result"] || payload["output"] || payload["data"] || payload["text"]
  end

  def tool_result_content(payload)
    payload["content"] || payload["result"] || payload["output"] || payload["data"] || payload["text"]
  end

  def payload_error?(payload)
    payload["error"].present? || payload["is_error"] == true || payload["status"].to_s == "error"
  end

  def usage_updates(payload)
    usage = payload["usage"].is_a?(Hash) ? payload["usage"] : payload
    {
      input_tokens: usage["input_tokens"],
      output_tokens: usage["output_tokens"],
      cache_creation_input_tokens: usage["cache_creation_input_tokens"],
      cache_read_input_tokens: usage["cache_read_input_tokens"] || usage["cached_input_tokens"]
    }
  end

  def log_terminal_result(payload, log_sink)
    usage = usage_updates(payload)
    message = "[muse result] outcome=#{payload['outcome'].presence || payload['status'].presence || 'success'}, turns=#{payload['turns'] || payload['num_turns']}, input_tokens=#{usage[:input_tokens]}, output_tokens=#{usage[:output_tokens]}"
    if (payload["turns"] || payload["num_turns"]).nil? && usage.values.all?(&:nil?)
      message << ", payload_keys=#{payload.keys.map(&:to_s).sort.join(',')}"
    end
    log_sink.call(message, kind: "system")
  end

  def sanitized_event_detail(payload, fallback:)
    sanitize(
      payload["error"].presence ||
        payload["message"].presence ||
        payload["detail"].presence ||
        payload_text(payload).presence ||
        fallback
    )
  end

  def diagnostic_event_detail(payload, fallback:)
    detail = sanitized_event_detail(payload, fallback: nil)
    return detail if detail.present?

    keys = payload.keys.map(&:to_s).sort
    sanitize("#{fallback} payload_keys=#{keys.join(',')} payload=#{payload.to_json}")
  end

  def muse_session_activity_probe(session_id)
    normalized_session_id = session_id.to_s
    return nil if @muse_home.blank? || !SESSION_ID_PATTERN.match?(normalized_session_id)

    sessions_root = File.join(@muse_home, ".local", "share", "muse", "sessions")
    session_log_path = nil
    next_discovery_at = nil
    lambda do
      unless session_log_path
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if next_discovery_at.nil? || now >= next_discovery_at
          session_log_path = Dir.glob(
            File.join(sessions_root, "*", "*", "*", normalized_session_id, "session.jsonl")
          ).first
          next_discovery_at = now + SESSION_LOG_DISCOVERY_INTERVAL_SECONDS
        end
      end
      session_log_mtime(session_log_path) if session_log_path
    end
  end

  def session_log_mtime(path)
    File.mtime(path)
  rescue SystemCallError
    nil
  end

  def classified_failure(detail, payload: {})
    { is_error: true, outcome: structured_failure_outcome(payload), final_text: detail }
  end

  # Exact Muse error_type / code values decide the outcome. Free text (the
  # detail, stderr, startup output) never does; unlisted values are a plain
  # run_failed and are logged so the table can grow.
  def structured_failure_outcome(payload)
    values = %w[code error_type].filter_map { |key| payload[key].to_s.strip.downcase.presence }
    outcome = values.filter_map { |value| FAILURE_OUTCOMES[value] }.first
    return outcome if outcome

    Rails.logger.warn("[muse] unmapped failure error_type/code: #{values.join('/')}") if values.any?
    "run_failed"
  end

  def apply_missing_terminal_failure!(metadata, runner_result)
    return if runner_result.success? && metadata[:startup_output].blank?

    detail = metadata[:startup_output].presence || process_failure_message(runner_result)
    metadata[:is_error] = true
    metadata[:final_text] = detail
    metadata[:outcome] = if runner_result.success?
      "error"
    else
      process_failure_outcome(runner_result)
    end
  end

  def cleanup_timeout?(metadata, runner_result)
    metadata[:outcome].present? && !metadata[:is_error] && (runner_result.timed_out || runner_result.silent_timed_out)
  end

  def capture_transcript(workspace_path:, session_id:, policy:, transcript_dir:, exec_jsonl:, log_sink:, stop_requested:)
    return { jsonl: redacted_exec_jsonl(exec_jsonl).presence, path: nil, export_failure: nil } if policy == :exec_jsonl
    return { jsonl: redacted_exec_jsonl(exec_jsonl).presence, path: nil, export_failure: nil } if session_id.blank?
    # The export path is built from the session id; never from one that
    # could leave transcript_dir.
    unless SESSION_ID_PATTERN.match?(session_id.to_s)
      return { jsonl: redacted_exec_jsonl(exec_jsonl).presence, path: nil, export_failure: nil }
    end

    FileUtils.mkdir_p(transcript_dir)
    path = File.join(transcript_dir, "muse-#{session_id}-#{policy}.jsonl")
    result = Syrus::Host::ProcessRunner.new(
      env: muse_env(workspace_path, muse_home: @muse_home),
      command: muse_export_command(session_id: session_id, path: path, redacted: policy == :redacted_export),
      mounts: Syrus::Host::ProcessRunner.mounts(workspace_path),
      network: "agent",
      timeout: 60,
      silent_timeout: 15,
      kind: "agent",
      run: current_run,
      workflow: current_run&.workflow,
      chat_session: current_chat_session,
      agent: current_agent,
      stop_requested: stop_requested,
      display_command: "muse export --session #{session_id} #{policy == :redacted_export ? '--redacted ' : ''}--out #{path}"
    ).run

    if result.success? && File.exist?(path)
      { jsonl: File.read(path), path: path, export_failure: nil }
    else
      failure = "Muse transcript export failed (#{process_failure_outcome(result)}); falling back to exec JSONL."
      log_sink.call("[muse transcript] #{failure.delete_prefix('Muse transcript ').delete_suffix('.')}", kind: "system")
      { jsonl: transcript_with_export_failure(exec_jsonl, failure), path: nil, export_failure: failure }
    end
  rescue Errno::ENOENT
    failure = "Muse transcript export command unavailable; falling back to exec JSONL."
    log_sink.call("[muse transcript] #{failure.delete_prefix('Muse transcript ').delete_suffix('.')}", kind: "system")
    { jsonl: transcript_with_export_failure(exec_jsonl, failure), path: nil, export_failure: failure }
  end

  def process_start_failure(error)
    detail = sanitize("Muse process failed to start: #{error.message}")
    Syrus::Host::InvocationResult.new(
      turns: nil,
      exit_status: nil,
      timed_out: false,
      is_error: true,
      outcome: START_FAILED_OUTCOME,
      final_text: detail,
      session_id: @session_id,
      transcript_jsonl: failure_transcript_jsonl(
        transcript_jsonl: nil,
        primary_detail: detail,
        outcome: START_FAILED_OUTCOME,
        session_id: @session_id,
        export_failure: nil
      ),
      transcript_path: nil,
      process_outcome: "process_failed",
      silent_timed_out: false,
      stopped: false,
      operator_killed: false,
      aliveness_failed: false
    )
  end

  def muse_export_command(session_id:, path:, redacted:)
    command = [ "muse", "export", "--session", session_id ]
    command << "--redacted" if redacted
    command + [ "--out", path ]
  end

  def process_outcome(result)
    return "succeeded" if result.success?

    process_failure_outcome(result)
  end

  def process_failure_outcome(result)
    return "operator_killed" if result.operator_killed?
    return "aliveness_failed" if result.aliveness_failed?
    return "silent_timed_out" if result.silent_timed_out?
    return "timed_out" if result.timed_out?
    return "stopped" if result.stopped?
    return "process_failed" if result.exit_status.present?

    "unknown_process_failure"
  end

  def process_failure_message(result)
    detail =
      if result.operator_killed?
        "the process was killed by an operator"
      elsif result.aliveness_failed?
        "the parent process disappeared before the runner observed a clean exit"
      elsif result.silent_timed_out?
        "the process produced no output before the silent timeout"
      elsif result.timed_out?
        "the process exceeded the wall-clock timeout"
      elsif result.stopped?
        "the process was stopped before completion"
      elsif result.exit_status
        "the process exited with status #{result.exit_status}"
      else
        "the process exited without a status"
      end

    "Muse process ended without a terminal event: #{detail}."
  end

  def normalize_transcript_policy(policy)
    normalized = policy.to_s.strip.presence&.to_sym || DEFAULT_TRANSCRIPT_POLICY
    return normalized if TRANSCRIPT_POLICIES.include?(normalized)

    raise ArgumentError, "unknown Muse transcript policy: #{policy.inspect}"
  end

  def sanitize(text)
    redact(text).safe_byteslice(0, STARTUP_ERROR_MAX_BYTES)
  end

  def redact(text)
    sanitized = CommandRedactor.redact(text.to_s)
    sanitized = sanitized.gsub(@api_key, "[redacted]") if @api_key.present?
    sanitized
  end

  def redacted_exec_jsonl(exec_jsonl)
    redact(exec_jsonl)
  end

  def failure_transcript_jsonl(transcript_jsonl:, primary_detail:, outcome:, session_id:, export_failure:)
    transcript = transcript_jsonl.to_s.dup
    export_event = transcript_export_failure_event(export_failure)
    transcript = transcript.delete_suffix(export_event) if export_event.present?
    transcript << "\n" if transcript.present? && !transcript.end_with?("\n")
    transcript << {
      record_type: "event",
      payload_type: "run.terminal.failed",
      payload: {
        outcome: outcome,
        message: sanitize(primary_detail),
        session_id: session_id
      }.compact
    }.to_json << "\n"
    transcript << export_event if export_event.present?
    transcript
  end

  def transcript_with_export_failure(exec_jsonl, failure)
    transcript = redacted_exec_jsonl(exec_jsonl)
    transcript << "\n" if transcript.present? && !transcript.end_with?("\n")
    transcript << transcript_export_failure_event(failure)
  end

  def transcript_export_failure_event(failure)
    return "" if failure.blank?

    {
      record_type: "event",
      payload_type: "syrus.transcript.export_failed",
      payload: { message: sanitize(failure) }
    }.to_json << "\n"
  end

  def current_run = Thread.current[:syrus_current_run]

  def current_chat_session = Thread.current[:syrus_current_chat_session]

  def current_agent
    Thread.current[:syrus_current_agent] ||
      (Syrus::Host::AgentRecord.find_or_create_for!(current_run || current_chat_session) if current_run || current_chat_session)
  end
end
