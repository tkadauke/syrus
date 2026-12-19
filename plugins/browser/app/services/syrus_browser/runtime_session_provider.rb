require "socket"

module SyrusBrowser
  # DOC-17's first concrete RuntimeSessionProvider: a headless-Chromium
  # session driving the repo's own dev server, via the same
  # PreviewProcessLauncher / Syrus::Host::AgentPreviewRegistry the workflow
  # start_preview MCP tool uses -- one dev-server-start-and-health-check
  # implementation shared across both call sites, not two.
  #
  # `snapshot`/`inspect` deliberately delegate into the browser_* MCP tool
  # classes (ScreenshotTool/SnapshotTool) rather than re-driving Playwright
  # directly: those tools are the ones Coding Mode agents already call by
  # name for semantic targeting (see SessionContext), so routing this
  # provider's own capture paths through them keeps exactly one
  # implementation of "how a browser session is driven," not two.
  class RuntimeSessionProvider
    include Syrus::Host::RuntimeSessionProvider

    SessionNotFoundError = Class.new(StandardError)

    DEFAULT_PORT = 3001

    class << self
      def provider_key = "browser"
      def display_name = "Browser"

      # A repository/workspace is a candidate for the browser provider when
      # it has a resolvable preview start command -- the same signal
      # start_preview already uses to decide whether the "Start Preview"
      # affordance should exist at all.
      def detect(_repository, config)
        workspace_path = config[:workspace_path] || config["workspace_path"]
        return false if workspace_path.blank?

        Syrus::Host::PreviewCommandSource.new(workspace_path).resolve.present?
      end

      def capabilities(_repository, _config)
        {
          stream: "screenshot",
          input: %w[click fill type hover keyboard pointer touch drag drop upload],
          inspect: %w[semantic_dom stable_refs screenshot wait],
          build: %w[dev_server hot_reload],
          artifacts: %w[screenshots logs],
          interaction: %w[click fill hover keyboard pointer touch drag drop upload evaluate],
          viewport: %w[resize emulate]
        }
      end
    end

    def start_session(workspace_ref, config)
      config = config.to_h.symbolize_keys

      # Attribute the preview's setup, seed and server processes to the Run
      # that asked for them, so they appear in that Run's process list
      # instead of floating unowned on the Workflow.
      run = config[:runtime_session]&.run
      launcher = Syrus::Host::PreviewProcessLauncher.new(workspace_ref, run: run)
      result = if config[:port]
        launcher.launch!(key: workspace_ref, port: Integer(config[:port]))
      else
        Syrus::Host::AgentPreviewRegistry.with_available_port(DEFAULT_PORT) do |port|
          launcher.launch!(key: workspace_ref, port: port)
        end
      end

      if config[:runtime_session]
        begin
          launch_result = launch(config[:runtime_session].id, url: result.url)
          raise SessionNotFoundError, "browser failed to open #{result.url}" if launch_result[:error]
        rescue StandardError
          Syrus::Host::AgentPreviewRegistry.kill(workspace_ref)
          raise
        end
      end

      { workspace_ref: workspace_ref, pid: result.pid, port: result.port, url: result.url }
    end

    def session_live?(session_id)
      runtime_session = find_runtime_session(session_id)
      preview = running_preview_for!(runtime_session)
      Process.kill(0, Integer(preview.fetch(:pid)))
      Socket.tcp("127.0.0.1", Integer(preview.fetch(:port)), connect_timeout: 1, &:close)
      true
    rescue SessionNotFoundError, Errno::ECONNREFUSED, Errno::ESRCH, Errno::ETIMEDOUT, SocketError
      false
    end

    def build_or_reload(session_id, options)
      runtime_session = find_runtime_session(session_id)
      Syrus::Host::AgentPreviewRegistry.kill(runtime_session.workspace_ref)
      start_session(runtime_session.workspace_ref, options.to_h.merge(runtime_session: runtime_session))
    end

    def launch(session_id, options)
      runtime_session = find_runtime_session(session_id)
      options = options.to_h.symbolize_keys
      preview = running_preview_for!(runtime_session)

      url = options[:url].presence || "http://127.0.0.1:#{preview[:port]}#{options[:path].presence || '/'}"
      response = NavigateTool.call(server_context: browser_context_for(runtime_session), url: url)
      tool_response_to_hash(response)
    end

    def snapshot(session_id, options = {})
      runtime_session = find_runtime_session(session_id)
      params = options.to_h.symbolize_keys.slice(:element, :target)

      response = ScreenshotTool.call(server_context: browser_context_for(runtime_session), **params)
      tool_response_to_hash(response)
    end

    # `session_id` defaults to nil (rather than being required) so a bare
    # `#inspect` call — RSpec failure output, pry, logging — raises
    # NotImplementedError instead of an ArgumentError; see the interface
    # module's own doc comment.
    def inspect(session_id = nil, options = nil)
      raise NotImplementedError, "#{self.class}#inspect requires a session_id" if session_id.nil?

      runtime_session = find_runtime_session(session_id)
      response = SnapshotTool.call(server_context: browser_context_for(runtime_session))
      tool_response_to_hash(response)
    end

    # The caller must hold an active input-mode RuntimeControlLease (DOC-17's
    # Shared Human/Agent Control) before any interaction or viewport mutation
    # reaches the shared browser session. Core tags generic runtime_input
    # payloads with the caller owner ("agent" or "user"); Browser translates
    # the neutral event shape into Playwright-backed operations on the page.
    def input(session_id, event)
      runtime_session = find_runtime_session(session_id)
      event = event.to_h.stringify_keys
      owner = event.delete("_runtime_control_owner").presence || "agent"
      response = if owner == "user"
        lease = user_input_lease_for(runtime_session)
        RuntimeInputEvent.for(event).deliver(runtime_session, owner: owner, lease: lease) if lease
      else
        Syrus::Host::RuntimeControlLease.with_agent_input_control(runtime_session) do |lease|
          RuntimeInputEvent.for(event).deliver(runtime_session, owner: owner, lease: lease)
        end
      end

      unless response
        Syrus::Host::RuntimeControlLease.audit_input_rejected!(runtime_session: runtime_session, event: event)
        return { error: "lease_required", message: "the #{owner} must hold an active input lease before sending input events" }
      end

      result = tool_response_to_hash(response)
      result.merge(delivered: !result[:error])
    end

    def logs(session_id, cursor, _options)
      runtime_session = find_runtime_session(session_id)
      log_path = resolved_log_path(runtime_session.workspace_ref)
      log_path = readable_log_path(log_path, runtime_session.workspace_ref)
      return { entries: [], cursor: cursor.to_i } unless log_path

      lines = File.readlines(log_path, chomp: true)
      start_index = cursor.to_i.clamp(0, lines.size)
      entries = lines[start_index..] || []

      { entries: entries, cursor: start_index + entries.size }
    rescue Errno::ENOENT
      { entries: [], cursor: cursor.to_i }
    end

    def stop_session(session_id)
      runtime_session = find_runtime_session(session_id)
      SessionRegistry.kill(SessionContext.for_runtime_session(runtime_session).session_key)
      Syrus::Host::AgentPreviewRegistry.kill(runtime_session.workspace_ref)
      true
    end

    private

    def find_runtime_session(session_id)
      return session_id if session_id.is_a?(Syrus::Host::RuntimeSessionRecord)

      Syrus::Host::RuntimeSessionRecord.find(session_id)
    end

    def running_preview_for!(runtime_session)
      Syrus::Host::AgentPreviewRegistry.get(runtime_session.workspace_ref) ||
        raise(SessionNotFoundError, "no running dev server for session #{runtime_session.id} — call start_session first")
    end

    def browser_context_for(runtime_session)
      { runtime_session: runtime_session }
    end

    def user_input_lease_for(runtime_session)
      runtime_session.runtime_control_leases.active.held_by("user").for_mode("input").first
    end

    def tool_response_to_hash(response)
      if response.respond_to?(:error?)
        { error: response.error?, content: response.content }
      else
        result = response.is_a?(Hash) ? response["result"] : nil
        content = result.is_a?(Hash) ? Array(result["content"]) : []
        { error: result.is_a?(Hash) && result["isError"] == true, content: content }
      end
    end

    def resolved_log_path(workspace_path)
      source = Syrus::Host::PreviewCommandSource.new(workspace_path).resolve
      raw_path = source&.log_paths&.first
      return nil if raw_path.blank? || workspace_path.blank?

      absolute = Pathname.new(raw_path).absolute? ? File.expand_path(raw_path) : File.expand_path(raw_path, workspace_path)
      workspace_root = File.expand_path(workspace_path)
      return unless absolute == workspace_root || absolute.start_with?("#{workspace_root}/")

      absolute
    end

    def readable_log_path(log_path, workspace_path)
      return if log_path.blank? || workspace_path.blank?

      real_path = File.realpath(log_path)
      real_workspace = File.realpath(workspace_path)
      return unless real_path == real_workspace || real_path.start_with?("#{real_workspace}/")

      real_path
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP
      nil
    end
  end
end
