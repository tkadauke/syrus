require "mcp"
require "json"
require "base64"

module SyrusBrowser
  # Base class for granular browser-control MCP tools (see McpToolSet).
  # Most tools are thin proxies to the per-Run @playwright/mcp subprocess:
  # a subclass declares `proxies upstream_tool_name, our_key => upstream_key`
  # and inherits .call, which forwards the request to the Run's browser
  # Session and translates the response back into our own tool-name/argument
  # surface. browser_navigate and browser_close override .call for their own
  # local behavior (loopback guard / session teardown) but still reuse the
  # shared ok/error helpers here.
  class BrowserTool < MCP::Tool
    class << self
      attr_accessor :upstream_tool_name, :argument_key_map, :argument_alias_map

      def proxies(upstream_tool_name, argument_key_map = {})
        self.upstream_tool_name = upstream_tool_name
        self.argument_key_map = argument_key_map
      end

      def argument_aliases(argument_alias_map = {})
        self.argument_alias_map = argument_alias_map
      end

      # Opt-in flag for tools whose upstream response can carry captured
      # evidence (image content blocks) that should be routed through the
      # call's ArtifactSink -- see #translate. Most proxied tools (click,
      # fill, navigate, ...) have nothing to capture and leave this false.
      def captures_artifact!
        @captures_artifact = true
      end

      def captures_artifact?
        !!@captures_artifact
      end

      def captures_metadata?
        false
      end

      # Opt-in flag for tools that deliver real pointer/keyboard input to a
      # shared Runtime Session (DOC-17's Shared Human/Agent Control) -- click,
      # fill, hover, drag, drop, file_upload, and evaluate (arbitrary JS can
      # dispatch synthetic click/keyboard events or set form field values,
      # simulating the same input the other gated tools perform). These are
      # the only working way to drive pointer/keyboard input today
      # (RuntimeSessionProvider#input itself still answers
      # "not_yet_supported"), so without this check an agent could bypass the
      # runtime_acquire_control lease entirely by calling these tools
      # directly instead of going through runtime_input. Viewport mutations
      # are gated for the same reason: they change shared browser state and
      # must serialize with operator takeover. Navigate/close/snapshot/
      # screenshot/wait_for stay ungated: navigation is also
      # how runtime_launch drives the initial page load (which must not
      # itself require a pre-acquired lease), and the rest are observational
      # or session-lifecycle actions, not "input" in DOC-17's capability
      # sense. Enforcement only applies when the call targets an actual
      # RuntimeSession. A workflow Run reaching the browser Runtime Session it
      # started itself (a visual review's own preview) is that session's
      # controller and is granted the lease on demand -- its tool surface has
      # no runtime_acquire_control for browser sessions -- unless an operator
      # or another agent holds input control, which still blocks it.
      def requires_input_lease!
        @requires_input_lease = true
      end

      def requires_input_lease?
        !!@requires_input_lease
      end

      def call(server_context:, **params)
        params = normalize_argument_aliases(params)
        missing = missing_required_arguments(params)
        return error(missing_arguments_message(missing)) if missing.any?

        with_browser_session(server_context, params) do |context, session|
          response = session.call_tool(name: upstream_tool_name, arguments: upstream_arguments(params))
          translate(response, artifact_sink: context.artifact_sink, metadata: capture_metadata(session, params))
        end
      rescue SessionContext::NoActiveSessionError => e
        error(e.message)
      rescue MCP::Client::ServerError => e
        error("browser tool #{tool_name} failed: #{e.message}")
      rescue StandardError => e
        error("#{e.class}: #{e.message}")
      end

      def ok(data)
        MCP::Tool::Response.new([ { type: "text", text: JSON.generate(data) } ])
      end

      def error(message)
        MCP::Tool::Response.new([ { type: "text", text: "Error: #{message}" } ], error: true)
      end

      private

      def with_browser_session(server_context, params)
        context = SessionContext.resolve(server_context)
        runtime_session = context.owner if context.owner.is_a?(Syrus::Host::RuntimeSessionRecord)
        unless requires_input_lease? && runtime_session
          return yield(context, SessionRegistry.fetch(context.session_key))
        end

        owner = server_context[:runtime_control_owner].to_s == "user" ? "user" : "agent"
        if owner == "agent"
          Syrus::Host::RuntimeControlLease.ensure_run_input_control!(runtime_session: runtime_session, run: context.run) if context.run
          response = Syrus::Host::RuntimeControlLease.with_agent_input_control(runtime_session) do |lease|
            session = SessionRegistry.fetch(context.session_key)
            audit_event = server_context[:runtime_input_event] || params.merge(tool: tool_name)
            lease.record_input!(audit_event, sensitive: sensitive_input?(session, params))
            yield(context, session)
          end
          return response if response
        else
          lease = runtime_session.runtime_control_leases.active.held_by("user").for_mode("input").first
          if lease
            session = SessionRegistry.fetch(context.session_key)
            audit_event = server_context[:runtime_input_event] || params.merge(tool: tool_name)
            lease.record_input!(audit_event, sensitive: sensitive_input?(session, params))
            return yield(context, session)
          end
        end

        Syrus::Host::RuntimeControlLease.audit_input_rejected!(runtime_session: runtime_session, event: { tool: tool_name })
        error(
          "lease_required: the #{owner} must hold an active runtime_acquire_control(mode: \"input\") " \
          "lease on this Runtime Session before calling #{tool_name}."
        )
      end

      # Whether the recorded copy of this input must hide its typed text even
      # when the text itself does not look like a secret. Tools that type text
      # override this with a check of the target element.
      def sensitive_input?(_session, _params) = false

      def missing_required_arguments(params)
        required = Array(input_schema_value.to_h.dig(:required))
        required.select do |key|
          value = params[key.to_sym]
          value.nil? || (value.respond_to?(:blank?) ? value.blank? : value.to_s.empty?)
        end
      end

      def missing_arguments_message(keys)
        "browser tool #{tool_name} requires #{keys.join(", ")}. " \
          "Call browser_snapshot first, then pass the exact target/ref from the snapshot; " \
          "do not invent selectors or pass undefined targets."
      end

      def upstream_arguments(params)
        argument_key_map.each_with_object({}) do |(our_key, upstream_key), arguments|
          arguments[upstream_key] = params[our_key] if params.key?(our_key)
        end
      end

      def normalize_argument_aliases(params)
        normalized = params.dup
        argument_alias_map.to_h.each do |canonical_key, aliases|
          canonical = canonical_key.to_sym
          next if present_argument?(normalized[canonical])

          Array(aliases).each do |alias_key|
            value = normalized[alias_key.to_sym]
            next unless present_argument?(value)

            normalized[canonical] = value
            break
          end
        end
        normalized
      end

      def present_argument?(value)
        !(value.nil? || (value.respond_to?(:blank?) ? value.blank? : value.to_s.empty?))
      end

      def translate(response, artifact_sink: nil, metadata: {})
        result = response.is_a?(Hash) ? response["result"] : nil
        content = result.is_a?(Hash) ? Array(result["content"]) : []
        content = content.map { |block| block.is_a?(Hash) ? block.transform_keys(&:to_sym) : block }
        err = result.is_a?(Hash) && result["isError"] == true

        capture_artifacts!(content, artifact_sink, metadata:) if captures_artifact? && artifact_sink && !err

        MCP::Tool::Response.new(content.presence || [ { type: "text", text: "" } ], error: err)
      end

      # Best-effort: a capture failure must never turn a successful browser
      # action into a tool error -- the agent already got its response.
      def capture_artifacts!(content, artifact_sink, metadata: {})
        content.each do |block|
          next unless block.is_a?(Hash) && block[:type] == "image" && block[:data].present?

          evidence = artifact_sink.capture(
            bytes: Base64.decode64(block[:data].to_s),
            content_type: block[:mimeType].presence || "image/png",
            title: "#{tool_name} capture", metadata:
          )
          content << { type: "text", text: "Draft visual evidence ID: #{evidence.stable_id}" } if evidence.is_a?(Syrus::Host::WorkflowVisualEvidence)
        end
      rescue StandardError => e
        Rails.logger.warn("[SyrusBrowser::BrowserTool] artifact capture failed: #{e.class}: #{Syrus::Host::CommandRedactor.redact(e.message)}")
      end


      def capture_metadata(session, params)
        return {} unless captures_metadata?
        response = session.call_tool(name: "browser_evaluate", arguments: {
          "function" => "() => ({page:{url:location.href,path:location.pathname,title:document.title},viewport:{width:innerWidth,height:innerHeight,device_scale_factor:devicePixelRatio},device:(window.__syrusEmulation&&window.__syrusEmulation.preset)||null})"
        })
        text = response.dig("result", "content")&.find { |block| block["type"] == "text" }&.dig("text")
        body = text.to_s.strip
        parsed = JSON.parse(body)
        parsed["subject"] = { "type" => "snapshot_ref", "ref" => params[:target] } if params[:target].present?
        parsed
      rescue JSON::ParserError
        result = body.to_s[/(?:\A|\n)### Result\s*\n(?<json>.*?)(?=\n### |\z)/m, :json]
        parsed = begin
          JSON.parse(result.to_s)
        rescue JSON::ParserError
          return {}
        end
        parsed["subject"] = { "type" => "snapshot_ref", "ref" => params[:target] } if params[:target].present?
        parsed
      rescue StandardError => e
        Rails.logger.warn("[SyrusBrowser::BrowserTool] screenshot metadata capture failed: #{e.class}: #{Syrus::Host::CommandRedactor.redact(e.message)}")
        {}
      end
    end
  end
end
