# Builders for the Monitors investigation specs: a monitor whose target is
# linked to a repository, a confirmed failure with an incident, and the call an
# investigation agent makes to report.
module MonitorInvestigations
  def investigation_admin = @investigation_admin ||= Factories.user(admin: true)

  def investigation_repository = @investigation_repository ||= Factories.repository(user: investigation_admin)

  # A monitor of `policy` whose target is linked to a repository.
  def investigable_monitor(policy: "investigate", handling: "offer_fix", linked: true)
    target = create_target(name: "target-#{SecureRandom.hex(3)}", repository_id: (investigation_repository.id if linked))
    monitor = create_monitor_with_version(name: "m-#{SecureRandom.hex(3)}", target: target,
      definition: Monitors::DefinitionValidator.new(target: target).call(definition).definition)
    monitor.update!(alert_policy: policy, product_regression_handling: handling)
    monitor
  end

  # A confirmed failure, which opens the monitor's incident.
  def open_investigable_incident(monitor, outcome: "assertion_failed")
    confirm_failure(monitor, outcome: outcome)
    Monitors::Incident.where(monitor_id: monitor.id).order(:id).last
  end

  # Starts the investigation of `incident` the way an operator does.
  def start_investigation(incident, started_by: "operator")
    result = Monitors::Investigations::Starter.new.call(incident, started_by: started_by, actor: investigation_admin)
    expect(result).to be_ok
    result.value
  end

  # The tool-call context of the agent of the investigation's Job.
  def agent_context(investigation) = { run: investigate_run_of(Syrus::Host::Jobs.find(investigation.reload.job_id)) }

  # The Run of the Job's investigate step, which is what its agent calls from.
  def investigate_run_of(job)
    step = job.workflows.last.steps.find_by!(kind: "investigate")
    step.runs.first || Run.create!(job: job, step: step, trigger_kind: "investigation", agent_provider: job.agent_provider, state: "running")
  end

  def submit_investigation(investigation, arguments)
    response = Monitors::WorkflowToolSet.new.handle("submit_monitor_investigation", arguments, agent_context(investigation))
    body = JSON.parse(response.content.first[:text])
    [ response, body ]
  end

  def fix_job_proposal(title: "Fix the health check", description: "The health endpoint answers 500; restore it.")
    { "kind" => "fix_job", "title" => title, "description" => description }
  end

  def failing_step_result(incident) = incident.failing_root_run.step_results.find_by!(step_id: incident.step_id)

  def report_for(investigation, verdict: "product_regression", proposal: fix_job_proposal, evidence: nil, summary: "The endpoint regressed.")
    evidence ||= [ { "type" => "step_result", "id" => failing_step_result(investigation.incident).id } ]
    submit_investigation(investigation, { "verdict" => verdict, "summary" => summary, "evidence" => evidence, "proposal" => proposal }.compact)
  end
end

RSpec.configure { |config| config.include MonitorInvestigations, :monitors }
