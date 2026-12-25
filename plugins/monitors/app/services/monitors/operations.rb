module Monitors
  # The operations the MCP tools perform, by tool name.
  module Operations
    BY_TOOL = {
      "monitor_create" => "Create",
      "monitor_update" => "Update",
      "monitor_pause" => "Pause",
      "monitor_resume" => "Resume",
      "monitor_run_now" => "RunNow",
      "monitor_acknowledge" => "Acknowledge",
      "monitor_dry_run" => "DryRun",
      "monitor_investigate" => "Investigate"
    }.freeze

    def self.for(tool_name) = "#{name}::#{BY_TOOL.fetch(tool_name.to_s)}".constantize
  end
end
