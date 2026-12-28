require "fileutils"
require "json"

class CodexInvocation
  DEFAULT_TIMEOUT_SECONDS = Syrus::Host::AgentRuntime.default_timeout_seconds
  MCP_STARTUP_TIMEOUT_SECONDS = 60
  MCP_TOOL_TIMEOUT_SECONDS = 120
  STARTUP_ERROR_MAX_BYTES = 4.kilobytes
  # Outcomes for a failure Codex reported without a structured reason.
  GENERIC_ERROR_OUTCOMES = %w[error turn_failed].freeze

  # Syrus pins no Codex model of its own: with none configured, config.toml
  # names no model and Codex runs the account's default. A pinned default
  # outlived the model it named -- ChatGPT sign-in retired it, and every Codex
  # chat and Run failed until a deploy replaced it. SYRUS_CODEX_MODEL pins one
  # instance-wide; a routing rule candidate's `model` pins one per rule.
  def self.configured_model
    ENV["SYRUS_CODEX_MODEL"].to_s.strip.presence
  end

  def initialize(workspace_path, prompt:, api_key: nil,
                 log_sink: ->(*, **) { },
                 runner: nil,
                 timeout: DEFAULT_TIMEOUT_SECONDS,
                 codex_home: nil,
                 mcp_server: nil,
                 mcp_servers: nil,
                 model: nil,
                 effort_level: nil,
                 env: nil,
                 resume_session_id: nil,
                 resume_transcript_jsonl: nil,
                 stop_requested: -> { false },
                 process_started: ->(_process) { },
                 startup_timing: nil,
                 workload_policy: nil)
    @workspace_path = workspace_path.to_s
    @prompt = prompt
    @api_key = api_key
    @log_sink = log_sink
    @runner = runner || method(:default_runner)
    @timeout = timeout
    @codex_home = codex_home&.to_s
    @mcp_server = mcp_server
    @mcp_servers = mcp_servers
    @model = model.presence || self.class.configured_model
    @effort_level = effort_level.to_s.strip.presence
    @env = env || {}
    @resume_session_id = resume_session_id
    @resume_transcript_jsonl = resume_transcript_jsonl
    @stop_requested = stop_requested
    @process_started = process_started
    @startup_timing = startup_timing || StartupTiming.new(source: "codex")
    @workload_policy = workload_policy
  end

  def run
    @runner.call(
      workspace_path: @workspace_path,
      prompt: @prompt,
      api_key: @api_key,
      log_sink: @log_sink,
      timeout: @timeout,
      codex_home: @codex_home,
      mcp_server: @mcp_server,
      mcp_servers: @mcp_servers,
      model: @model,
      effort_level: @effort_level,
      env: @env,
      resume_session_id: @resume_session_id,
      resume_transcript_jsonl: @resume_transcript_jsonl,
      stop_requested: @stop_requested,
      process_started: @process_started,
      startup_timing: @startup_timing,
      **(@workload_policy ? { workload_policy: @workload_policy } : {})
    )
  end

  class StartupTiming
    # Stages that are genuinely filesystem/config-bound "chat startup" work.
    # Deliberately excludes process_spawn (Syrus::Host::ProcessRunner instruments that
    # uniformly across providers -- see
    # Syrus::Host::ProcessRunner#record_chat_process_spawn_latency! -- so bridging it here
    # too would double-count the same stage) and the post-spawn provider
    # round-trip markers (first_agent_event, mcp_startup, first_agent_message,
    # usage_probe), which measure waiting on the model or a network API, not
    # local storage -- folding those into "chat_startup.*" would blur exactly
    # the provider-vs-storage-latency distinction this instrumentation exists
    # to draw.
    CHAT_STARTUP_STAGES = %w[
      codex_home_prepare config_write transcript_restore
      auth_refresh_lock auth_prepare auth_persist
    ].freeze

    def initialize(source:, sink: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @source = source
      @sink = sink || ->(event) { Rails.logger.info("[codex startup] #{event}") }
      @clock = clock
      @seen = {}
    end

    def now = @clock.call

    def measure(stage, **metadata)
      started_at = now
      result = yield
      record(stage, started_at: started_at, **metadata)
      result
    end

    def record(stage, started_at:, once: false, **metadata)
      return if once && @seen[stage]

      @seen[stage] = true
      elapsed_ms = ((now - started_at) * 1000).round(1)
      fields = { source: @source, stage: stage, elapsed_ms: elapsed_ms }.merge(metadata).compact
      @sink.call(fields.map { |key, value| "#{key}=#{value.inspect}" }.join(" "))
      report_chat_startup_phase(stage, elapsed_ms, metadata)
    rescue StandardError => e
      Rails.logger.warn("[codex startup] timing sink failed: #{e.class}: #{e.message}")
    end

    private

    # Only chat-scoped timers (source: "codex_chat", see
    # ChatProviders::Codex#invoke) feed production observability under the
    # shared "chat_startup.*" phase namespace -- the default workflow-side
    # timer (source: "codex") keeps logging to Rails.logger only, unchanged.
    def report_chat_startup_phase(stage, elapsed_ms, metadata)
      return unless @source == "codex_chat"
      return unless CHAT_STARTUP_STAGES.include?(stage.to_s)

      chat_session = Thread.current[:syrus_current_chat_session]
      Syrus::Host::PerformanceLogging.report_duration(
        "chat_startup.#{stage}",
        elapsed_ms,
        metadata: { provider: "codex", chat_session_id: chat_session&.id }.merge(metadata).compact,
        capture_host_pressure: true
      )
    end
  end

  private

  def default_runner(workspace_path:, prompt:, api_key:, log_sink:, timeout:,
                     codex_home:, mcp_server: nil, mcp_servers: nil, model: nil, effort_level: nil,
                     env: nil,
                     resume_session_id: nil, resume_transcript_jsonl: nil,
                     stop_requested: -> { false }, process_started: ->(_process) { },
                     startup_timing: StartupTiming.new(source: "codex"), workload_policy: nil)
    codex_home = codex_home.presence || File.join(Dir.home, ".codex")
    startup_timing.measure("codex_home_prepare") { FileUtils.mkdir_p(codex_home) }
    startup_timing.measure("config_write") { write_config(codex_home, mcp_servers || mcp_server, model, effort_level) }
    restored_resume = startup_timing.measure("transcript_restore", resume: resume_session_id.present?) do
      restore_resume_transcript(codex_home, resume_session_id, resume_transcript_jsonl, log_sink)
    end
    effective_resume_session_id = restored_resume == :resume_unavailable ? nil : resume_session_id

    env = codex_env(api_key: api_key, codex_home: codex_home).merge(env || {})
    cmd = codex_command(workspace_path: workspace_path,
                        resume_session_id: effective_resume_session_id)

    metadata = {
      turns: nil,
      is_error: false,
      outcome: nil,
      final_text: nil,
      session_id: nil,
      startup_output: nil,
      input_tokens: nil,
      output_tokens: nil,
      cache_creation_input_tokens: nil,
      cache_read_input_tokens: nil
    }
    current_run = Thread.current[:syrus_current_run]
    current_chat_session = Thread.current[:syrus_current_chat_session]
    current_agent =
      Thread.current[:syrus_current_agent] ||
      (Syrus::Host::AgentRecord.find_or_create_for!(current_run || current_chat_session) if current_run || current_chat_session)
    process_start_requested_at = startup_timing.now
    output_start_requested_at = process_start_requested_at
    mcp_server_names = normalized_mcp_servers(mcp_servers || mcp_server).keys
    oversized_record_reported = false
    runner_result = Syrus::Host::ProcessRunner.new(
      env: env,
      command: cmd,
      stdin_data: prompt,
      mounts: Syrus::Host::ProcessRunner.agent_mounts(workspace_path, codex_home),
      network: "agent",
      timeout: timeout,
      # See Syrus::Host::AgentRuntime.silent_timeout_seconds — same rationale
      # for codex: continuous JSONL streaming, prolonged silence is
      # a wedged process, not normal pacing.
      silent_timeout: Syrus::Host::AgentRuntime.silent_timeout_seconds,
      kind: "agent",
      run: current_run,
      workflow: current_run&.workflow,
      chat_session: current_chat_session,
      agent: current_agent,
      stop_requested: stop_requested,
      on_spawned_process: ->(process) {
        startup_timing.record("process_spawn", started_at: process_start_requested_at, pid: process.try(:pid))
        process_started.call(process)
      },
      workload_policy: workload_policy,
      max_output_line_bytes: Syrus::Host::AgentRuntime.max_event_bytes,
      on_output_line_too_long: Syrus::Host::AgentRuntime.oversized_event_handler("Codex"),
      on_output_line: ->(line) do
        startup_timing.record("first_agent_event", started_at: output_start_requested_at, once: true)
        update = process_event(line, log_sink)
        if update&.delete(:assistant_text_seen)
          startup_timing.record("first_agent_message", started_at: output_start_requested_at, once: true)
        end
        if update&.delete(:mcp_seen)
          startup_timing.record(
            "mcp_startup",
            started_at: output_start_requested_at,
            once: true,
            status: "connected",
            servers: mcp_server_names.join(",")
          )
        end
        merge_event_update!(metadata, update) if update
      end,
      on_output_line_fragment: ->(_fragment) do
        next if oversized_record_reported

        oversized_record_reported = true
        log_sink.call(
          "[codex output] oversized JSONL record omitted from the run log",
          kind: "system"
        )
      end
    ).run
    if !runner_result.success? && metadata[:outcome].blank? && metadata[:startup_output].present?
      metadata[:is_error] = true
      metadata[:outcome] = "error"
      metadata[:final_text] = metadata[:startup_output]
    end
    log_codex_resume_failure(effective_resume_session_id, runner_result, metadata, log_sink)
    record_mcp_startup_outcome(startup_timing, mcp_server_names, metadata, output_start_requested_at)

    # Same cleanup-timeout guard as ClaudeInvocation: if the provider
    # already emitted a successful result, don't fail on cleanup timeouts.
    provider_succeeded = metadata[:outcome].present? && !metadata[:is_error]
    cleanup_timeout    = provider_succeeded && (runner_result.timed_out || runner_result.silent_timed_out)

    transcript_path = rollout_path_for(codex_home, metadata[:session_id])
    transcript_jsonl = read_transcript(transcript_path)
    ran_model = reported_model(transcript_jsonl)
    outcome = catalog_model_outcome(metadata, codex_home, ran_model.presence || model) || metadata[:outcome]
    Syrus::Host::InvocationResult.new(
      turns: metadata[:turns],
      exit_status: cleanup_timeout ? 0 : runner_result.exit_status,
      timed_out: !cleanup_timeout && (runner_result.timed_out || runner_result.silent_timed_out),
      is_error: metadata[:is_error],
      outcome: outcome,
      final_text: metadata[:final_text],
      session_id: metadata[:session_id],
      transcript_path: transcript_path,
      transcript_jsonl: transcript_jsonl,
      model: ran_model,
      input_tokens: metadata[:input_tokens],
      output_tokens: metadata[:output_tokens],
      cache_creation_input_tokens: metadata[:cache_creation_input_tokens],
      cache_read_input_tokens: metadata[:cache_read_input_tokens]
    )
  end

  # Called once the process has fully exited. `startup_timing.record`'s
  # `once: true` guard means this is a no-op whenever the in-flight
  # "connected" event already fired from a real `mcp_tool_call` item — it
  # only fills in the outcome for a run that never produced that evidence,
  # so a required-server handshake failure is never misreported as startup
  # success just because *some* output line arrived first.
  def record_mcp_startup_outcome(startup_timing, mcp_server_names, metadata, started_at)
    if mcp_server_names.empty?
      startup_timing.record("mcp_startup", started_at: started_at, once: true, status: "missing")
      return
    end

    status = metadata[:is_error] ? "failed" : "pending"
    startup_timing.record(
      "mcp_startup",
      started_at: started_at,
      once: true,
      status: status,
      servers: mcp_server_names.join(",")
    )
  end

  # The prompt is delivered on stdin (see `stdin_data:` in default_runner),
  # not as a positional arg. `codex exec -` reads the prompt from stdin; the
  # trailing `-` is codex's stdin sentinel. Passing a large prompt on argv
  # instead would overrun Linux's 128 KiB per-argument limit (MAX_ARG_STRLEN)
  # and fail with Errno::E2BIG "Argument list too long".
  def codex_command(workspace_path:, resume_session_id:)
    common = [ "--dangerously-bypass-approvals-and-sandbox", "--json" ]
    if resume_session_id.present?
      [ "codex", "exec", "resume", *common, resume_session_id, "-" ]
    else
      [ "codex", "exec", "--cd", workspace_path, *common, "-" ]
    end
  end

  def codex_env(api_key:, codex_home:)
    Syrus::Host::ProcessRunner.forwarded_env(
      Syrus::Host::AgentRuntime.forwarded_env_keys,
      extra: Syrus::Host::WorkspaceDependencyEnv.for(@workspace_path).merge(
        "CODEX_HOME" => codex_home,
        "CODEX_API_KEY" => api_key.presence
      )
    )
  end

  def write_config(codex_home, mcp_servers, model, effort_level)
    FileUtils.mkdir_p(codex_home)
    path = File.join(codex_home, "config.toml")
    content = codex_config_toml(mcp_servers, model: model, effort_level: effort_level)
    return :unchanged if File.exist?(path) && File.read(path) == content

    File.write(path, content)
    :written
  end

  def codex_config_toml(mcp_servers, model:, effort_level: nil)
    lines = [
      'cli_auth_credentials_store = "file"',
      'approval_policy = "never"'
    ]
    lines << "model = #{toml_string(model)}" if model.present?
    lines << "model_reasoning_effort = #{toml_string(effort_level)}" if effort_level.present? && effort_level != "none"

    normalized_mcp_servers(mcp_servers).each do |name, server|
      lines += [
        "",
        "[mcp_servers.#{name}]",
        "command = #{toml_string(server.fetch(:command))}",
        "args = #{toml_array(server.fetch(:args, []))}",
        "required = #{server.fetch(:required, true) ? 'true' : 'false'}",
        "startup_timeout_sec = #{server.fetch(:startup_timeout_sec, MCP_STARTUP_TIMEOUT_SECONDS)}",
        "tool_timeout_sec = #{server.fetch(:tool_timeout_sec, MCP_TOOL_TIMEOUT_SECONDS)}"
      ]

      env = Syrus::Host::AgentSidecarEnvironment.filter_for_agent_config(server)
      if env.any?
        lines << ""
        lines << "[mcp_servers.#{name}.env]"
        env.each do |key, value|
          lines << "#{key} = #{toml_string(value)}"
        end
      end
    end

    lines.join("\n") + "\n"
  end

  def normalized_mcp_servers(value)
    return {} unless value
    if value.key?(:command) || value.key?("command")
      return { "syrus-mcp-sidecar" => value.transform_keys(&:to_sym) }
    end

    value.to_h.transform_keys(&:to_s).transform_values do |server|
      server.transform_keys(&:to_sym)
    end
  end

  def toml_string(value)
    JSON.generate(value.to_s)
  end

  def toml_array(values)
    "[#{values.map { |value| toml_string(value) }.join(', ')}]"
  end

  def process_event(line, log_sink)
    event = JSON.parse(line.strip)
    return malformed_startup_output(line, log_sink) unless event.is_a?(Hash)

    case event["type"]
    when "thread.started"
      { session_id: event["thread_id"] }
    when "turn.completed"
      usage = event["usage"] || {}
      log_sink.call(
        "[codex result] input_tokens=#{usage['input_tokens']}, output_tokens=#{usage['output_tokens']}, reasoning_output_tokens=#{usage['reasoning_output_tokens']}",
        kind: "system"
      )
      { turns: 1, is_error: false, outcome: "success" }
        .merge(
          input_tokens: usage["input_tokens"],
          output_tokens: usage["output_tokens"],
          cache_creation_input_tokens: nil,
          cache_read_input_tokens: usage["cached_input_tokens"]
        )
    when "turn.failed"
      codex_error_update(event["error"] || event["message"] || "turn failed", "turn_failed", log_sink)
    when "error"
      codex_error_update(event["message"] || event["error"] || "error", "error", log_sink)
    when "item.started", "item.completed"
      process_item_event(event, log_sink)
    else
      nil
    end
  rescue JSON::ParserError
    malformed_startup_output(line, log_sink)
  end

  def malformed_startup_output(line, log_sink)
    detail = sanitize_startup_output(line.chomp)
    log_sink.call(detail)
    detail.present? ? { startup_output: detail } : nil
  end

  # Outcome comes from the structured upstream error body only (see
  # CodexErrorClassifier); the message text is just logged and reported.
  def codex_error_update(message, generic_outcome, log_sink)
    detail = message.is_a?(Hash) ? (message["message"] || message.to_json).to_s : message.to_s
    outcome = CodexErrorClassifier.outcome_for(message)
    detail = codex_error_detail(detail) if outcome == Syrus::Host::ProviderUsageLimit::OUTCOME
    log_sink.call("[codex error] #{detail}", kind: "system")
    { is_error: true, outcome: outcome || generic_outcome, final_text: detail }
  end

  # A terminal stream may report the same failure twice: first as a structured
  # `error`, then as a generic `turn.failed`. Keep the structured outcome; the
  # later event may add detail, but cannot make the decision less specific.
  def merge_event_update!(metadata, update)
    update = update.compact
    if GENERIC_ERROR_OUTCOMES.include?(update[:outcome]) &&
        metadata[:outcome].present? && !GENERIC_ERROR_OUTCOMES.include?(metadata[:outcome])
      update = update.except(:outcome)
    end
    metadata.merge!(update)
  end

  def codex_error_detail(message)
    [ "model #{@model}", message.to_s ].compact.join(": ")
  end

  def sanitize_startup_output(line)
    text = line.to_s
    sanitized = redact_model_metadata_body(text)
    return sanitized if sanitized != text

    text.safe_byteslice(0, STARTUP_ERROR_MAX_BYTES)
  end

  def redact_model_metadata_body(text)
    marker = /body:\s*/i.match(text)
    return text unless marker

    before_body = text.byteslice(0, marker.end(0))
    body = text.byteslice(marker.end(0)..)
    body_bytes = body&.bytesize || 0
    "#{before_body}[model metadata body omitted, #{body_bytes} bytes]"
  end

  def process_item_event(event, log_sink)
    item = event["item"] || {}
    status = item["status"] || event["type"].sub("item.", "")
    item_id = event["id"].presence || item["call_id"].presence || item["id"].presence
    case item["type"]
    when "agent_message"
      text = item["text"].to_s
      log_sink.call(text, kind: "assistant_text") if text.present?
      { final_text: text, assistant_text_seen: text.present? }
    when "mcp_tool_call"
      tool_name = codex_mcp_item_tool_name(item)
      return nil if tool_name.blank?

      if item["error"]
        error_content = codex_item_error_content(item)
        error_message = codex_item_error_message(error_content)
        log_sink.call(
          "[codex mcp] #{tool_name} #{status}: #{error_message}",
          kind: "tool_result",
          tool_name: tool_name,
          tool_result_content: error_content,
          tool_result_error: true,
          tool_use_id: item_id
        )
      elsif item["result"]
        log_sink.call(
          "[codex mcp] #{tool_name} #{status}",
          kind: "tool_result",
          tool_name: tool_name,
          tool_result_content: item["result"],
          tool_result_error: false,
          tool_use_id: item_id
        )
      else
        log_sink.call(
          "[codex mcp] #{tool_name} #{status}",
          kind: "tool_call",
          tool_name: tool_name,
          tool_input: item["arguments"],
          tool_use_id: item_id
        )
      end
      { mcp_seen: true }
    when "command_execution"
      command = item["command"].to_s
      return nil if command.blank?

      if item["output"] || item["error"]
        result_content =
          if item["error"].present?
            codex_item_error_content(item, prefer_output: true)
          else
            item["output"]
          end
        log_sink.call(
          "[codex command] #{command} #{status}",
          kind: "tool_result",
          tool_name: "bash",
          tool_result_content: result_content,
          tool_result_error: item["error"].present?,
          tool_use_id: item_id
        )
      else
        log_sink.call(
          "[codex command] #{command} #{status}",
          kind: "tool_call",
          tool_name: "bash",
          tool_input: { "command" => command },
          tool_use_id: item_id
        )
      end
      nil
    when "file_change"
      log_sink.call("[codex file] #{item['path']} #{status}", kind: "system")
      nil
    else
      nil
    end
  end

  def codex_item_error_content(item, prefer_output: false)
    error = item["error"]
    if prefer_output
      return item["output"] if item["output"].present?
      return item["result"] if item["result"].present?
    end

    return error["message"] if error.is_a?(Hash) && error["message"].present?
    return error if error.is_a?(String) && error.present?
    return item["output"] if item["output"].present?
    return item["result"] if item["result"].present?
    return error if error.is_a?(Hash) && error.present?

    "Codex reported tool failure without details."
  end

  def codex_item_error_message(content)
    if content.is_a?(Array)
      text = content.filter_map { |part| part["text"] if part.is_a?(Hash) }.join("\n")
      return text if text.present?
    end

    return content if content.is_a?(String)

    JSON.generate(content)
  rescue JSON::GeneratorError
    content.to_s
  end

  def codex_mcp_item_tool_name(item)
    raw_name = item["tool"].presence || item["tool_name"].presence || item["name"].presence
    return raw_name if item["server"].blank? && raw_name.to_s.include?(".")

    [ item["server"], raw_name ].compact.join(".")
  end

  def codex_mcp_tool_name(item)
    raw_name = item["tool"].presence || item["tool_name"].presence || item["name"].presence
    return raw_name if raw_name.to_s.start_with?("mcp__")

    server = item["server"].presence
    tool = raw_name
    if server.blank? && raw_name.to_s.include?(".")
      server, tool = raw_name.to_s.split(".", 2)
    end
    return nil if server.blank? && tool.blank?

    [ "mcp", server, tool ].compact.join("__")
  end

  def rollout_path_for(codex_home, session_id)
    return nil if session_id.blank?
    return nil unless canonical_rollout_session_id?(session_id)

    Dir.glob(File.join(codex_home, "sessions", "**", canonical_rollout_glob(session_id))).max_by { |path| File.mtime(path) }
  end

  # A turn that failed with no structured classification, on a model the
  # account's catalog no longer lists, failed because the provider refused the
  # model. `codex exec --json` reports that refusal as prose only (from Codex
  # 0.174 it drops the error's code, and a refusal raised while compacting a
  # resumed session never had one), so without this the failure stays generic:
  # retried on the same provider, never failed over. Only a generic failure is
  # reconsidered, and only when the catalog positively lacks the model.
  def catalog_model_outcome(metadata, codex_home, model)
    return nil unless metadata[:is_error] && GENERIC_ERROR_OUTCOMES.include?(metadata[:outcome].to_s)
    return nil unless CodexModelCatalog.for(codex_home).includes?(model) == false

    Syrus::Host::ProviderModelUnsupported::OUTCOME
  end

  def read_transcript(path)
    return nil if path.blank? || !File.exist?(path)
    File.read(path)
  end

  # The model this invocation's turn ran on, as Codex recorded it in the
  # rollout: each turn's `turn_context` names its model, and
  # `thread_settings_applied` names it when settings change. A resumed rollout
  # holds every earlier turn, so the last entry is this one's.
  def reported_model(transcript_jsonl)
    transcript_jsonl.to_s.each_line.reverse_each do |line|
      next unless line.include?("turn_context") || line.include?("thread_settings_applied")

      entry = JSON.parse(line) rescue next
      payload = entry["payload"]
      next unless payload.is_a?(Hash)

      model = if entry["type"] == "turn_context"
        payload["model"]
      elsif payload["type"] == "thread_settings_applied"
        payload.dig("thread_settings", "model")
      end
      return model.to_s.strip if model.present?
    end
    nil
  end

  # Restores a resumable rollout for `session_id` and returns its path, or
  # `:resume_unavailable` to tell the caller to start a fresh Codex session.
  #
  # The governing rule is: only ever leave a rollout Codex can actually read.
  # A rollout is resumable only in Codex's on-disk vocabulary (`session_meta` /
  # `response_item` / `event_msg`). `jsonl` here is the transcript synthesized
  # from ChatMessage rows, which uses Codex's *stdout event* vocabulary
  # (`thread.started` / `item.*`). Writing that over a rollout -- which is what
  # this method used to do unconditionally, to strip per-turn MCP invocation
  # tokens -- left Codex unable to find session metadata. Codex then reported
  # the rollout as empty and failed the turn, and because the next turn
  # overwrote it again, the chat could never recover.
  #
  # So: prefer Codex's own rollout and redact tokens from it in place; accept a
  # supplied transcript only when it is itself in the on-disk format; otherwise
  # start fresh rather than plant a file Codex will reject.
  def restore_resume_transcript(codex_home, session_id, jsonl, log_sink)
    return if session_id.blank?

    existing_path = rollout_path_for(codex_home, session_id)

    if existing_path.present?
      existing = read_transcript(existing_path)

      if CodexRolloutSanitizer.native?(existing)
        sanitized = CodexRolloutSanitizer.call(existing)
        File.write(existing_path, sanitized) unless sanitized == existing
        return existing_path
      end

      # The stored rollout is unreadable to Codex. A supplied transcript that
      # *is* in the on-disk format is a strict improvement over it, so prefer
      # that; otherwise this session cannot be resumed at all.
      if CodexRolloutSanitizer.native?(jsonl)
        File.write(existing_path, CodexRolloutSanitizer.call(jsonl))
        return existing_path
      end

      # Auto-repair: most chats reaching here were bricked by the overwrite
      # described above. Starting a fresh Codex session keeps the chat usable.
      # The conversation is not lost -- ChatMessage rows remain its record --
      # but Codex's own thread continuity for it does not survive.
      log_sink.call(
        "[codex resume] stored rollout for session #{session_id} is not in Codex's resumable " \
        "format; starting a fresh Codex session",
        kind: "system"
      )
      return :resume_unavailable
    end

    path = canonical_rollout_path_for(codex_home, session_id)
    unless path
      log_sink.call(
        "[codex resume] could not derive a canonical rollout path for session #{session_id}; starting a fresh Codex session",
        kind: "system"
      )
      return :resume_unavailable
    end

    # A rollout Codex wrote may sit under a non-canonical filename; promote it.
    # Fall back to a supplied transcript only when it is in the on-disk format.
    salvaged = read_transcript(noncanonical_rollout_path_for(codex_home, session_id))
    restorable = [ salvaged, jsonl ].find { |candidate| CodexRolloutSanitizer.native?(candidate) }

    if restorable.blank?
      log_sink.call(
        "[codex resume] no resumable rollout stored for session #{session_id}; starting a fresh Codex session",
        kind: "system"
      )
      return :resume_unavailable
    end

    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, CodexRolloutSanitizer.call(restorable))
    path
  end

  def canonical_rollout_path_for(codex_home, session_id, time: Time.now.utc)
    return nil unless canonical_rollout_session_id?(session_id)

    dir = File.join(codex_home, "sessions", time.strftime("%Y/%m/%d"))
    filename = "rollout-#{time.strftime('%Y-%m-%dT%H-%M-%S')}-#{session_id}.jsonl"
    File.join(dir, filename)
  end

  def canonical_rollout_glob(session_id)
    "rollout-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]-[0-9][0-9]-[0-9][0-9]-#{session_id}.jsonl"
  end

  def canonical_rollout_session_id?(session_id)
    session_id.to_s.match?(/\A[A-Za-z0-9][A-Za-z0-9._-]{0,200}\z/)
  end

  def noncanonical_rollout_path_for(codex_home, session_id)
    return nil unless canonical_rollout_session_id?(session_id)

    Dir.glob(File.join(codex_home, "sessions", "**", "*#{session_id}.jsonl"))
      .reject { |path| File.basename(path).match?(rollout_filename_regex(session_id)) }
      .max_by { |path| File.mtime(path) }
  end

  def rollout_filename_regex(session_id)
    /\Arollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-#{Regexp.escape(session_id)}\.jsonl\z/
  end

  def log_codex_resume_failure(session_id, runner_result, metadata, log_sink)
    return if session_id.blank?
    return if runner_result.success? && metadata[:outcome] == "success"

    reason = metadata[:final_text].presence || metadata[:outcome].presence || "codex exited with status #{runner_result.exit_status || 'unknown'}"
    log_sink.call(
      "[codex resume] resume for session #{session_id} did not complete successfully: #{reason}",
      kind: "system"
    )
  end
end
