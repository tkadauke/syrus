module ManualAgenticRun
  REPAIR_KINDS = %w[manual_agentic_run break_glass_repair].freeze

  def self.publication_target(job)
    job.slice(:repository_id, :branch_name, :pr_number, :external_pr_number).merge(
      "repository" => job.repository.slug,
      "pr_repository_id" => job.effective_pr_repository.id,
      "pr_repository" => job.effective_pr_repository.slug
    )
  end

  def self.requires_fresh_confirmation?(workflow)
    workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind ||
      (workflow.trigger_kind == Workflows::ManualAgenticRun.trigger_kind &&
        workflow.artifact("manual_agentic_run_github_access") == true)
  end
end
