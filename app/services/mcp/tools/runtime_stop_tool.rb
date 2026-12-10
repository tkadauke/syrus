require "mcp"

module Mcp::Tools
  class RuntimeStopTool < MCP::Tool
    extend RuntimeSessionToolSupport

    tool_name "runtime_stop"

    description <<~DESC
      Tear down a Runtime Session (DOC-17): stops the underlying
      process/device/browser session and marks it stopped. Defaults to the
      chat's primary active session when `session_id` is omitted. Requires an
      active agent-owned `lifecycle` Runtime Control Lease.
    DESC

    input_schema(
      properties: {
        session_id: { description: "Runtime Session id. Defaults to the chat's primary active session." }
      }
    )

    class << self
      def call(session_id: nil, server_context:)
        owner, guard = runtime_owner_from(server_context)
        return guard if guard

        session, error = resolve_runtime_session(owner, session_id)
        return error if error

        if session.stopped?
          RuntimeControlLease.revoke_for_stop!(runtime_session: session)
          return Mcp::Tools.success(runtime_session_payload(session.reload).merge(control_lease: nil))
        end

        lease = require_runtime_control(session, "lifecycle", owner)
        operation = RuntimeSessions::Operation.new(
          session: session, kind: :stop, lease: lease, supersede: true, success_state: "stopped", active_state: "stopping"
        )
        result = operation.call { provider_instance_for(session).stop_session(session.id) }
        if result.error && !result.timed_out?
          return Mcp::Tools.invalid(I18n.t("mcp.runtime_stop.failed", error: result.error.message))
        end
        return Mcp::Tools.invalid(result.error) if result.timed_out?

        Mcp::Tools.success(runtime_session_payload(session.reload).merge(control_lease: lease_payload(lease.reload)))
      rescue RuntimeSessions::Operation::AlreadyActive
        Mcp::Tools.invalid(I18n.t("mcp.runtime_stop.already_in_progress"))
      rescue RuntimeSessionProviders::ConfigurationError => e
        Mcp::Tools.invalid(e.message)
      rescue RuntimeControlLease::ControlRequired => e
        Mcp::Tools.invalid(e.message)
      rescue StandardError => e
        session&.update!(last_error: "#{e.class}: #{e.message}")
        Mcp::Tools.invalid("failed to stop runtime session: #{e.message}")
      end
    end
  end
end
