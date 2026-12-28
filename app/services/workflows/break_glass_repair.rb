module Workflows
  class BreakGlassRepair < ManualAgenticRun
    def self.trigger_kind = "break_glass_repair"
    def self.required_toolchain = "gh_broker"
  end
end
