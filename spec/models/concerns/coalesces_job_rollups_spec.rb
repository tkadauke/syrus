require "rails_helper"

RSpec.describe CoalescesJobRollups, :app_events do
  # Every job.updated rollup the block sends for +job+.
  def rollups_for(job)
    sent = []
    allow(AppEvents).to receive(:broadcast).and_wrap_original do |original, **event|
      sent << event if event[:type] == "job.updated" && event[:id] == job.id
      original.call(**event)
    end
    yield
    sent
  end

  # Triaging a Job launches it: the event's callbacks create its Workflow,
  # its Steps and its first Run, and the commit hook of each of those saves
  # sent the Job's rollup on its own.
  it "sends one rollup for a Job's launch, carrying every change the launch made" do
    repository = Factories.repository
    job = Job.create!(user: repository.user, owner_user: repository.user, repository: repository, issue_number: 42)

    rollups = rollups_for(job) { job.advance_after_triage! }

    expect(job.workflows).not_to be_empty
    expect(rollups.size).to eq(1)
    expect(rollups.first[:changed]).to include("state", "workflow.created", "step.created")
  end

  # Cancelling a Workflow cancels its Steps and Runs too, each a save of
  # its own.
  it "sends one rollup for a transition that propagates to the Workflow's Steps and Runs" do
    workflow = Factories.job.workflows.sole

    rollups = rollups_for(workflow.job) { workflow.cancel! }

    expect(workflow.steps.reload).to all(be_cancelled)
    expect(rollups.size).to eq(1)
    expect(rollups.first[:changed]).to include("workflow.updated", "step.updated", "run.updated")
  end
end
