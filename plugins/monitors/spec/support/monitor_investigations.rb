# Builders for the investigation specs: a target linked to a repository, and a
# monitor whose confirmed failure opens an incident the way a run does.
module MonitorInvestigations
  def investigation_owner = @investigation_owner ||= Factories.user(admin: true)

  def investigation_repository = @investigation_repository ||= Factories.repository(user: investigation_owner)

  def linked_target(repository: investigation_repository, **attributes)
    create_target(**{ name: "target-#{SecureRandom.hex(3)}", repository: repository }.merge(attributes))
  end

  def investigated_monitor(target: linked_target, **settings)
    monitor = create_monitor_with_version(name: "checkout-#{SecureRandom.hex(3)}", target: target)
    monitor.update!(settings) if settings.any?
    monitor
  end

  # A confirmed failure: returns the incident it opened.
  def incident_for(monitor, **options)
    confirm_failure(monitor, **options)
    monitor.incidents.order(:id).last
  end

  # The investigation of `incident`, reported through the real submission path.
  def report(investigation, verdict: "product_regression", proposal: nil, evidence: nil, summary: "Why")
    proposal ||= { "kind" => "fix_job", "title" => "Fix the health endpoint", "description" => "The endpoint returns 500." }
    Monitors::Investigations::Submission.new.call(
      job_id: investigation.job_id, verdict: verdict, summary: summary, evidence: evidence || [], proposal: proposal
    )
  end

  def step_result_ref(incident) = { "kind" => "step_result", "id" => incident.last_run.step_results.first.id }
end

RSpec.configure { |config| config.include MonitorInvestigations, :monitors }
