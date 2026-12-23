require "puma"
require "mcp"
require "json"
require "stringio"

# Worker-local, persistent MCP sidecar daemon (persistent MCP
# sidecar and tool usage visibility). Disabled by default behind the
# `persistent_mcp_sidecar` feature — #start refuses to boot while the
# feature is off. WorkflowMcpTransportSelector and ChatMcpTransportSelector
# are the only things that decide whether a workflow agent invocation or a
# chat turn, respectively, actually points its MCP transport here instead of
# the existing per-run/per-turn stdio sidecars (Mcp::Sidecar); each requires
# the feature on, a passing #health_check, AND `capabilities` to include its
# own capability (WORKFLOW_TOOLS_CAPABILITY / CHAT_TOOLS_CAPABILITY),
# falling back to stdio (with a logged reason) otherwise. The two are
# independent: with the feature enabled, chat turns and workflow agents can
# route here once their capability is advertised.
#
# It proves the daemon can boot Rails once, hold one MCP::Server in memory,
# and answer a health/readiness check that enumerates tools and round-trips
# a no-op MCP request (the protocol-level `ping` method). The real chat MCP
# tool set (McpToolRegistry surface: :chat) is wired onto this daemon's
# MCP::Server (see #chat_tools, PersistentMcpDaemon::ChatToolDispatch). The
# Workflow tools are mounted as role-partitioned MCP servers under
# `/mcp/workflow/<role-token>` so the persistent daemon does not advertise a
# single workflow-role superset to every agent. Stdio-only CLIs spawn
# bin/syrus-mcp-proxy, which forwards to this daemon with a short-lived signed
# run token instead of booting Rails with worker secrets under the agent.
#
# Local-only: bound to loopback by default (SYRUS_PERSISTENT_MCP_HOST), and
# MCP requests are served through
# MCP::Server::Transports::StreamableHTTPTransport in stateless mode, which
# independently enforces DNS-rebinding/loopback host protections.
class PersistentMcpDaemon
  # The name this daemon reports in an MCP initialize handshake. Named here
  # because the release integration test asserts on it: chat reaches the
  # daemon through bin/syrus-mcp-proxy, so the daemon is the server that
  # answers a chat handshake.
  SERVER_NAME = "syrus-persistent-mcp-daemon".freeze

  DEFAULT_PORT = 4805
  DEFAULT_HOST = "127.0.0.1"

  HEALTH_PATH = "/healthz"
  MCP_PATH = "/mcp"
  WORKFLOW_MCP_PATH_PREFIX = "#{MCP_PATH}/workflow"

  # Key callers set in an MCP request's `_meta` to carry a signed
  # McpInvocationContext token. `_meta` is per-request (MCP::Server merges it
  # into the shared server_context Hash on every dispatch -- see
  # MCP::Server#server_context_with_meta), so this is how a per-call
  # context reaches a tool without any daemon-wide mutable "current
  # run"/"current chat" state.
  INVOCATION_CONTEXT_META_KEY = :syrus_invocation_context

  # `claude`/`codex` build the outbound JSON-RPC body themselves -- there is
  # no config surface to make either CLI attach a custom `_meta` key to every
  # tool call. An HTTP header IS under Syrus's control (both CLIs support a
  # static `headers` map for HTTP-type MCP servers), so a caller that cannot
  # set `_meta` directly attaches its signed McpInvocationContext token here
  # instead, and #call bridges it into `_meta` (see #inject_invocation_context)
  # before dispatch -- tools keep reading a single, transport-agnostic place
  # (server_context[:_meta][INVOCATION_CONTEXT_META_KEY]).
  INVOCATION_CONTEXT_HEADER = "X-Syrus-Invocation-Context"
  INVOCATION_CONTEXT_HEADER_ENV_KEY = "HTTP_X_SYRUS_INVOCATION_CONTEXT"

  # Advertised in #health_check's `capabilities` array once the real tool
  # sets are wired onto this daemon's MCP::Server instances. Chat has one
  # static server; workflow has one static server per agent role so tools/list
  # stays scoped like stdio mode even though the daemon process is shared.
  CHAT_TOOLS_CAPABILITY = "chat_tools"
  WORKFLOW_TOOLS_CAPABILITY = "workflow_tools"
  CAPABILITIES = [ CHAT_TOOLS_CAPABILITY, WORKFLOW_TOOLS_CAPABILITY ].freeze
  @ensure_started_mutex = Mutex.new

  WORKFLOW_TOOL_ROLES = (AgentRole::WORKFLOW_ROLES + [ AgentRole::AGENT_INSIGHT, AgentRole::COWORKER ]).freeze
  WORKFLOW_ROLE_PATH_TOKENS = WORKFLOW_TOOL_ROLES.index_with { |role| role.to_s.tr(":", "_") }.freeze
  WORKFLOW_ROLE_BY_PATH_TOKEN = WORKFLOW_ROLE_PATH_TOKENS.invert.freeze

  WORKFLOW_CONTEXT_USER = Struct.new(:admin?)
  WORKFLOW_CONTEXT_REPOSITORY = Struct.new(:id, :slug, :upstream_slug)
  WORKFLOW_CONTEXT_STEP = Struct.new(:kind)
  WORKFLOW_CONTEXT_RUN = Struct.new(:step)

  def self.port
    Integer(ENV.fetch("SYRUS_PERSISTENT_MCP_PORT", DEFAULT_PORT))
  end

  def self.host
    ENV.fetch("SYRUS_PERSISTENT_MCP_HOST", DEFAULT_HOST)
  end

  def self.start(host: self.host, port: self.port, require_feature: true)
    new(host: host, port: port, require_feature: require_feature).tap(&:start)
  end

  def self.ensure_started
    return nil unless auto_start_enabled?

    @ensure_started_mutex.synchronize do
      return @instance if @instance&.started?

      @instance = start
    end
  rescue StandardError => e
    Rails.logger.warn("[PersistentMcpDaemon] auto-start failed: #{e.class}: #{e.message}")
    nil
  end

  def self.auto_start_enabled?
    ENV.fetch("SYRUS_MCP_DAEMON_AUTO_START", Rails.env.test? ? "0" : "1") != "0"
  end

  def initialize(host: self.class.host, port: self.class.port, require_feature: true)
    @host = host
    @port = port
    @require_feature = require_feature
    @started_at = nil
  end

  def start
    raise "PersistentMcpDaemon: the persistent_mcp_sidecar feature is disabled" if @require_feature && !Feature.persistent_mcp_sidecar_enabled?
    raise "PersistentMcpDaemon: already started" if @server

    @started_at = Time.current
    @server = Puma::Server.new(method(:call))
    @server.add_tcp_listener(@host, @port)
    @thread = @server.run(true, thread_name: "persistent-mcp-daemon")
    Rails.logger.info("[PersistentMcpDaemon] listening on #{@host}:#{@port} worker_id=#{identity[:worker_id]}")
    self
  end

  def started?
    @server.present?
  end

  # The daemon starts while Rails boots, which on a worker is SolidQueue's
  # fork supervisor; its worker processes are forked from it and inherit the
  # listening socket but not the threads that serve it. When a deploy replaced
  # a Mac worker's supervisor, a forked worker still draining a long Run kept
  # that copy open: the kernel went on accepting connections nobody read, the
  # new supervisor could not bind the port, and every new Run's MCP health
  # check timed out. A child closes its copy so the port lives exactly as long
  # as the process serving it. It stays marked started, so it keeps using the
  # parent's daemon instead of binding a second one beside it.
  def release_inherited_listener!
    return unless @server

    @server.binder.ios.each { |io| io.close unless io.closed? }
  end

  def self.release_inherited_listener!
    @instance&.release_inherited_listener!
  rescue StandardError => e
    Rails.logger.warn("[PersistentMcpDaemon] could not release inherited listener: #{e.class}: #{e.message}")
  end

  # Ruby calls Process._fork for every fork, including SolidQueue's.
  module ReleaseListenerOnFork
    def _fork
      pid = super
      PersistentMcpDaemon.release_inherited_listener! if pid.zero?
      pid
    end
  end
  Process.singleton_class.prepend(ReleaseListenerOnFork) unless Process.singleton_class.include?(ReleaseListenerOnFork)

  # Blocks the caller until the server thread exits (SIGTERM/SIGINT handler
  # calling #stop, or a fatal error). Entry points call this to stay alive.
  def join
    @thread&.join
  end

  def stop
    return unless @server

    @server.stop(true)
    Rails.logger.info("[PersistentMcpDaemon] stopped")
  end

  # Rack entry point — also used directly by tests via Rack::MockRequest,
  # without opening a real TCP listener.
  def call(env)
    request = Rack::Request.new(env)

    if request.path == HEALTH_PATH
      health_response
    elsif workflow_mcp_path?(request.path)
      workflow_role = workflow_role_for_path(request.path)
      if workflow_role
        context_scoped_workflow_response(env, workflow_role) ||
          workflow_mcp_transport_for(workflow_role).call(inject_invocation_context(env))
      else
        not_found
      end
    elsif request.path == MCP_PATH || request.path.start_with?("#{MCP_PATH}/")
      if (response = context_scoped_chat_response(env))
        response
      else
        mcp_transport.call(inject_invocation_context(env))
      end
    else
      not_found
    end
  rescue StandardError => e
    Rails.logger.error("[PersistentMcpDaemon] #{e.class}: #{e.message}")
    json_response(500, error: "internal_error")
  end

  # Stable worker-local identity for diagnostics. Reuses
  # WorkerStorageIdentity's existing per-data-root UUID (already the stable
  # per-worker identity used for resume-queue routing) instead of minting a
  # parallel identity file; `pid` distinguishes the current process instance
  # across restarts of the same worker.
  def identity
    {
      worker_id: WorkerStorageIdentity.key,
      hostname: SyrusVersion.hostname,
      role: SyrusVersion.role,
      version: SyrusVersion.current,
      pid: Process.pid
    }
  end

  def mcp_server
    @mcp_server ||= MCP::Server.new(
      name: SERVER_NAME,
      tools: [ PersistentMcpDaemon::PingTool, PersistentMcpDaemon::InvocationContextTool ] + chat_tools,
      server_context: { identity: identity }
    )
  end

  # The full known chat MCP tool surface (every :chat and :coworker registry
  # entry plus enabled plugin chat tool definitions), each wrapped so
  # a call resolves its own per-invocation chat_session/tier/role from the
  # signed McpInvocationContext token in that request's `_meta` -- see
  # PersistentMcpDaemon::ChatToolDispatch for why a single static tool list
  # has to be the superset rather than a tier-exact one, and
  # PersistentMcpDaemon::ChatContextResolver for how the security-relevant
  # tiering/role/feature-flag gate is still enforced per call.
  def chat_tools
    @chat_tools ||= unique_tools(
      McpToolRegistry.tools(surface: :chat) +
        McpToolRegistry.tools(surface: :coworker) +
        evaluator_chat_tools +
        plugin_chat_tools
    )
      .map { |tool| PersistentMcpDaemon::ChatToolDispatch.wrap(tool) }
  end

  def evaluator_chat_tools
    context = McpToolContext.new(
      surface: :chat,
      role: AgentRole::CHAT_EVALUATOR,
      user: WORKFLOW_CONTEXT_USER.new(false)
    )
    McpToolPolicy.for(context)
  end

  def plugin_chat_tools
    @plugin_chat_tools ||= unique_tools(
      Syrus::Plugin::Toolkit.chat_tool_sets.flat_map do |tool_set|
        %i[essential deferred evaluator].flat_map do |tier|
          Mcp::Sidecar.mcp_tools_for(
            tool_set,
            tier: tier,
            policy: tier == :evaluator ? :evaluator : nil
          )
        end
      end
    )
  end

  def workflow_mcp_server_for(role)
    @workflow_mcp_servers ||= {}
    @workflow_mcp_servers.fetch(role) do
      @workflow_mcp_servers[role] = MCP::Server.new(
        name: "syrus-persistent-mcp-daemon-#{self.class.workflow_role_path_token(role)}",
        tools: [ PersistentMcpDaemon::PingTool, PersistentMcpDaemon::InvocationContextTool ] + workflow_tools(role),
        server_context: { identity: identity, workflow_role: role }
      )
    end
  end

  def workflow_tools(role)
    @workflow_tools ||= {}
    @workflow_tools.fetch(role) do
      tools = workflow_tool_contexts_for(role).flat_map do |context|
        policy_tools = McpToolPolicy.for(context)
        role.to_s == AgentRole::COWORKER ? policy_tools : policy_tools + Mcp::Sidecar.plugin_workflow_tools_for(context)
      end
      @workflow_tools[role] = tools.uniq { |tool| McpToolRegistry.tool_name_for(tool) }
        .map { |tool| PersistentMcpDaemon::WorkflowToolDispatch.wrap(tool) }
    end
  end

  def self.workflow_role_path_token(role)
    WORKFLOW_ROLE_PATH_TOKENS.fetch(role.to_s)
  end

  def self.workflow_role_path(role)
    "#{WORKFLOW_MCP_PATH_PREFIX}/#{workflow_role_path_token(role)}"
  end

  # Boots (or reuses) the in-memory MCP::Server, lists its tools, and
  # round-trips the protocol-level `ping` method — the "boot, enumerate
  # tools, accept a no-op request" proof this skeleton exists to provide.
  def health_check
    tools_result = dispatch("healthz-tools", "tools/list")
    ping_result = dispatch("healthz-ping", "ping")
    ping_ok = ping_result["result"] == {}
    workflow_tool_names = WORKFLOW_TOOL_ROLES.flat_map do |role|
      dispatch(
        "healthz-workflow-tools-#{self.class.workflow_role_path_token(role)}",
        "tools/list",
        server: workflow_mcp_server_for(role)
      ).dig("result", "tools")
    end.compact.map { |tool| tool["name"] }

    {
      status: ping_ok ? "ok" : "error",
      identity: identity,
      started_at: @started_at&.utc&.iso8601,
      uptime_seconds: @started_at ? (Time.current - @started_at).round(1) : nil,
      tools: Array(tools_result.dig("result", "tools")).map { |tool| tool["name"] },
      workflow_tools: workflow_tool_names.uniq.sort,
      workflow_paths: WORKFLOW_ROLE_PATH_TOKENS.transform_values { |token| "#{WORKFLOW_MCP_PATH_PREFIX}/#{token}" },
      capabilities: self.class::CAPABILITIES,
      ping_ok: ping_ok
    }
  rescue StandardError => e
    { status: "error", identity: identity, error: "#{e.class}: #{e.message}" }
  end

  private

  def unique_tools(tools)
    tools.uniq { |tool| tool.respond_to?(:name_value) ? tool.name_value : tool.name }
  end

  # Bridges INVOCATION_CONTEXT_HEADER into the JSON-RPC request's
  # `params._meta` so MCP::Server#server_context_with_meta (and, downstream,
  # tools reading server_context[:_meta]) see it exactly as they would if the
  # MCP client itself had set `_meta` -- see the constant comment above for
  # why a header bridge is necessary. A no-op (env returned unchanged) unless
  # the header is present on a POST with a single JSON-RPC object body;
  # anything else is left for the transport's own validation to reject.
  def inject_invocation_context(env)
    token = env[INVOCATION_CONTEXT_HEADER_ENV_KEY]
    return env if token.blank? || env["REQUEST_METHOD"] != "POST"

    request = Rack::Request.new(env)
    body_string = request.body.read
    request.body.rewind

    parsed = JSON.parse(body_string, symbolize_names: true)
    return env unless parsed.is_a?(Hash) && parsed[:method]

    params = parsed[:params].is_a?(Hash) ? parsed[:params] : {}
    meta = params[:_meta].is_a?(Hash) ? params[:_meta] : {}
    parsed[:params] = params.merge(_meta: meta.merge(INVOCATION_CONTEXT_META_KEY => token))

    new_body = JSON.generate(parsed)
    new_env = env.dup
    new_env["rack.input"] = StringIO.new(new_body)
    new_env["CONTENT_LENGTH"] = new_body.bytesize.to_s
    new_env
  rescue JSON::ParserError
    env
  end

  def dispatch(id, method, server: mcp_server)
    JSON.parse(server.handle_json({ jsonrpc: "2.0", id: id, method: method }.to_json))
  end

  def context_scoped_chat_response(env)
    return unless env["REQUEST_METHOD"] == "POST"

    request = Rack::Request.new(env)
    body_string = request.body.read
    request.body.rewind
    parsed = JSON.parse(body_string, symbolize_names: true)
    return unless parsed.is_a?(Hash) && %w[tools/list tools/call].include?(parsed[:method])
    if parsed[:method] == "tools/call"
      tool_name = parsed.dig(:params, :name)
      return if static_daemon_tool_name?(tool_name) || static_chat_tool_name?(tool_name)
    end

    meta = parsed.dig(:params, :_meta).is_a?(Hash) ? parsed.dig(:params, :_meta) : {}
    token = env[INVOCATION_CONTEXT_HEADER_ENV_KEY].presence || meta[INVOCATION_CONTEXT_META_KEY]
    return if token.blank?

    resolved = PersistentMcpDaemon::ChatContextResolver.resolve(
      identity: identity,
      _meta: meta.merge(INVOCATION_CONTEXT_META_KEY => token)
    )
    server = MCP::Server.new(
      name: "syrus-persistent-mcp-daemon",
      tools: [ PersistentMcpDaemon::PingTool, PersistentMcpDaemon::InvocationContextTool ] + wrapped_chat_tools(resolved.allowed_tools),
      server_context: { identity: identity }
    )
    body_string = body_with_invocation_context(parsed, meta: meta, token: token)

    json_response(200, JSON.parse(server.handle_json(body_string)))
  rescue JSON::ParserError
    nil
  rescue McpInvocationContext::InvalidContext => e
    json_response(
      200,
      jsonrpc: "2.0",
      id: parsed && parsed[:id],
      error: { code: -32001, message: "Unauthorized: invocation context #{e.class.name.demodulize}: #{e.message}" }
    )
  end

  def context_scoped_workflow_response(env, workflow_role)
    return unless env["REQUEST_METHOD"] == "POST"

    request = Rack::Request.new(env)
    body_string = request.body.read
    request.body.rewind
    parsed = JSON.parse(body_string, symbolize_names: true)
    return unless parsed.is_a?(Hash) && %w[tools/list tools/call].include?(parsed[:method])
    if parsed[:method] == "tools/call"
      tool_name = parsed.dig(:params, :name)
      return if static_daemon_tool_name?(tool_name) || static_workflow_tool_name?(workflow_role, tool_name)
    end

    meta = parsed.dig(:params, :_meta).is_a?(Hash) ? parsed.dig(:params, :_meta) : {}
    token = env[INVOCATION_CONTEXT_HEADER_ENV_KEY].presence || meta[INVOCATION_CONTEXT_META_KEY]
    return if token.blank?

    resolved = PersistentMcpDaemon::WorkflowContextResolver.resolve(
      identity: identity,
      workflow_role: workflow_role,
      _meta: meta.merge(INVOCATION_CONTEXT_META_KEY => token)
    )
    server = MCP::Server.new(
      name: "syrus-persistent-mcp-daemon-#{self.class.workflow_role_path_token(workflow_role)}",
      tools: [ PersistentMcpDaemon::PingTool, PersistentMcpDaemon::InvocationContextTool ] +
        wrapped_workflow_tools(resolved.allowed_tools),
      server_context: { identity: identity, workflow_role: workflow_role }
    )
    body_string = body_with_invocation_context(parsed, meta: meta, token: token)

    json_response(200, JSON.parse(server.handle_json(body_string)))
  rescue JSON::ParserError
    nil
  rescue McpInvocationContext::InvalidContext => e
    json_response(
      200,
      jsonrpc: "2.0",
      id: parsed && parsed[:id],
      error: { code: -32001, message: "Unauthorized: invocation context #{e.class.name.demodulize}: #{e.message}" }
    )
  end

  def body_with_invocation_context(parsed, meta:, token:)
    params = parsed[:params].is_a?(Hash) ? parsed[:params] : {}
    JSON.generate(
      parsed.merge(
        params: params.merge(_meta: meta.merge(INVOCATION_CONTEXT_META_KEY => token))
      )
    )
  end

  def static_chat_tool_name?(tool_name)
    return false if tool_name.blank?

    chat_tools.any? { |tool| McpToolRegistry.tool_name_for(tool) == tool_name.to_s }
  end

  def static_daemon_tool_name?(tool_name)
    return false if tool_name.blank?

    [ PersistentMcpDaemon::PingTool, PersistentMcpDaemon::InvocationContextTool ].any? do |tool|
      McpToolRegistry.tool_name_for(tool) == tool_name.to_s
    end
  end

  def static_workflow_tool_name?(role, tool_name)
    return false if tool_name.blank?

    workflow_tools(role).any? { |tool| McpToolRegistry.tool_name_for(tool) == tool_name.to_s }
  end

  def wrapped_chat_tools(tools)
    unique_tools(tools).map { |tool| PersistentMcpDaemon::ChatToolDispatch.wrap(tool) }
  end

  def wrapped_workflow_tools(tools)
    unique_tools(tools).map { |tool| PersistentMcpDaemon::WorkflowToolDispatch.wrap(tool) }
  end

  def mcp_transport
    @mcp_transport ||= MCP::Server::Transports::StreamableHTTPTransport.new(mcp_server, stateless: true)
  end

  def workflow_mcp_transport_for(role)
    @workflow_mcp_transports ||= {}
    @workflow_mcp_transports[role] ||= MCP::Server::Transports::StreamableHTTPTransport.new(workflow_mcp_server_for(role), stateless: true)
  end

  def workflow_role_for_path(path)
    token = path.delete_prefix("#{WORKFLOW_MCP_PATH_PREFIX}/").split("/", 2).first
    WORKFLOW_ROLE_BY_PATH_TOKEN[token]
  end

  def workflow_mcp_path?(path)
    path.start_with?("#{WORKFLOW_MCP_PATH_PREFIX}/")
  end

  def workflow_tool_contexts_for(role)
    repositories = [
      WORKFLOW_CONTEXT_REPOSITORY.new(0, "example/widgets", nil),
      WORKFLOW_CONTEXT_REPOSITORY.new(1, "tkadauke/syrus", nil)
    ]

    ([ nil ] + workflow_step_kinds_for_role(role).map { |kind| WORKFLOW_CONTEXT_RUN.new(WORKFLOW_CONTEXT_STEP.new(kind)) })
      .product(repositories)
      .map { |run, repository| workflow_tool_context_for(role, run: run, repository: repository) }
  end

  def workflow_step_kinds_for_role(role)
    Step::Kind.entries
      .select(&:agentic)
      .map(&:kind)
      .select { |kind| AgentRole.for_step_kind(kind) == role.to_s }
  end

  def workflow_tool_context_for(role, run:, repository:)
    McpToolContext.new(
      surface: :run,
      role: role,
      user: WORKFLOW_CONTEXT_USER.new(false),
      repository: repository,
      run: run,
      granted_capabilities: role.to_s == AgentRole::COWORKER ? McpToolRegistry.entries(surface: :coworker).filter_map(&:capability).uniq : [],
      interactive: false
    )
  end

  def health_response
    payload = health_check
    json_response(payload[:status] == "ok" ? 200 : 503, payload)
  end

  def not_found
    json_response(404, error: "not_found")
  end

  def json_response(status, payload)
    [ status, { "Content-Type" => "application/json" }, [ JSON.generate(payload) ] ]
  end
end
