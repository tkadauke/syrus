require "mcp"

module Mcp::Tools
  class RuntimeInputTool < MCP::Tool
    extend RuntimeSessionToolSupport

    tool_name "runtime_input"

    description <<~DESC
      Deliver a provider-neutral input event to a
      Runtime Session's target (DOC-17). The provider enforces DOC-17's
      shared-control lease: this fails with `lease_required` unless the
      agent currently holds an active "input" mode runtime_acquire_control
      lease on this session. A visual review holds input control of the
      sessions it started automatically, unless an operator or another
      agent has taken control. Defaults to the chat's primary active session
      when `session_id` is omitted.

      Providers may also expose leased viewport mutations through this tool.
      Browser sessions accept { "type": "resize", "width": 390,
      "height": 844 } and { "type": "emulate", ... } when those operations
      appear in the session's `capabilities.viewport` list.

      iOS simulator sessions take touch events: { "type": "tap", "ref": "s1e7" }
      (refs from runtime_inspect, valid until the next inspect or input),
      { "type": "tap", "x": 120, "y": 340 } (points; "space": "pixels" or
      normalized_x/normalized_y also work), { "type": "long_press", "ref": "s1e7" },
      { "type": "swipe", "direction": "up", "distance": 300 },
      { "type": "scroll", "direction": "down" }, { "type": "type", "text": "hello" },
      { "type": "button", "button": "home" } and { "type": "key", "key": "return" }.
    DESC

    input_schema(
      properties: {
        session_id: { description: "Runtime Session id. Defaults to the chat's primary active session." },
        event: {
          type: "object",
          description: "Provider-specific input event payload. Browser sessions use stable inspected refs, " \
                       "e.g. { \"type\": \"click\", \"target\": \"e3\" }, " \
                       "{ \"type\": \"fill\", \"target\": \"e4\", \"text\": \"name@example.com\" }, " \
                       "or { \"type\": \"key\", \"key\": \"Enter\" }. Terminal sessions may use " \
                       "{ \"type\": \"key\", \"key\": \"Ctrl+C\" }. Browser viewport mutations use " \
                       "{ \"type\": \"resize\", \"width\": 390, \"height\": 844 } or " \
                       "{ \"type\": \"emulate\", \"preset\": \"iphone-15-pro\" }. iOS simulator sessions use " \
                       "{ \"type\": \"tap\", \"ref\": \"s1e7\" } or { \"type\": \"tap\", \"x\": 120, \"y\": 340 }, " \
                       "{ \"type\": \"swipe\", \"direction\": \"up\" }, { \"type\": \"type\", \"text\": \"hello\" } " \
                       "and { \"type\": \"button\", \"button\": \"home\" }."
        }
      },
      required: %w[event]
    )

    class << self
      def call(event:, session_id: nil, server_context:)
        owner, guard = runtime_owner_from(server_context)
        return guard if guard

        return Mcp::Tools.invalid("event must be an object") unless event.is_a?(Hash)

        session, error = resolve_runtime_session(owner, session_id)
        return error if error

        # A visual review's Run controls the sessions it started; it is granted
        # input control here unless an operator or another agent holds it.
        RuntimeControlLease.ensure_run_input_control!(runtime_session: session, run: owner) if owner.is_a?(Run)

        with_provider_call(session, kind: "input", lease_mode: "input") do |provider|
          provider.input(session.id, event.merge(
            "_runtime_control_owner" => "agent",
            "_runtime_control_owner_ref" => runtime_owner_ref(owner)
          ))
        end
      end
    end
  end
end
