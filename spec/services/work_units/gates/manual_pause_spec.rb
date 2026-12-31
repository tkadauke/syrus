require "rails_helper"

RSpec.describe WorkUnits::Gates::ManualPause do
  let_it_be(:intent) { WorkIntent.create!(kind: "initial", state: "requested", scope_type: "job", scope_id: 123) }
  let_it_be(:unit) { WorkUnit.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123) }

  it "passes when no pause is requested" do
    expect(described_class.call(unit)).to be_pass
  end

  it "blocks when pause is requested" do
    unit.request_pause!

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.reason).to eq("manual_pause")
    expect(result.details).to include("pause_requested" => true)
  end

  it "blocks the unit of a Job paused by hand before the unit existed" do
    job = Factories.job_record(manual_paused: true, manual_paused_at: 1.hour.ago)
    workflow = Workflow.create!(job:, trigger_kind: "rebase", state: "queued")
    rebase_intent = WorkIntent.create!(kind: "rebase", state: "requested", repository: job.repository, scope_type: "job",
      scope_id: job.id, actor: job.user, source_type: "spec")
    rebase = WorkUnit.create!(work_intent: rebase_intent, kind: "rebase", state: "queued", repository: job.repository,
      scope_type: "job", scope_id: job.id, workflow:)

    expect(described_class.call(rebase)).to be_blocked
  end

  it "keeps a paused Job's rebase out of the repository's rebase slots once scheduled" do
    job = Factories.job_record(manual_paused: true, manual_paused_at: 1.hour.ago)
    workflow = Workflow.create!(job:, trigger_kind: "rebase", state: "queued")
    rebase_intent = WorkIntent.create!(kind: "rebase", state: "requested", repository: job.repository, scope_type: "job",
      scope_id: job.id, actor: job.user, source_type: "spec")
    rebase = WorkUnit.create!(work_intent: rebase_intent, kind: "rebase", state: "queued", repository: job.repository,
      scope_type: "job", scope_id: job.id, workflow:)

    WorkUnits::Scheduler.evaluate!(rebase, gates: [ described_class ])

    expect(rebase.reload.blocked_reason).to eq("manual_pause")
    expect(RebaseWorkflowSelector.active_in_repository(job.repository)).to be_empty
  end
end
