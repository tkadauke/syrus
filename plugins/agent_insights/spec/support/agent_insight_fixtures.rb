module AgentInsightFixtures
  def insight_job(repository:, user: repository.user, **attrs)
    Factories.job_record(user: user, repository: repository, kind: "agent_insight", issue_number: nil, priority: "low", **attrs)
  end

  def build_insight_run(repository:, user: repository.user, **attrs)
    Factories.job_with_run(
      user: user, repository: repository, kind: "agent_insight", issue_number: nil, priority: "low",
      workflow_attrs: { trigger_kind: "agent_insight" }, step_attrs: { kind: "agent_insight_run" }, **attrs
    ).runs.sole
  end
end
