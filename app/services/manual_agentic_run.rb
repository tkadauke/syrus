module ManualAgenticRun
  REPAIR_KINDS = %w[manual_agentic_run break_glass_repair].freeze

  def self.requires_fresh_confirmation?(workflow)
    workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind ||
      (workflow.trigger_kind == Workflows::ManualAgenticRun.trigger_kind &&
        workflow.artifact("manual_agentic_run_github_access") == true)
  end
end
