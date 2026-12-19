require "rails_helper"

RSpec.describe MaintenanceTaskRunJob do
  it "uses its stable Active Job id as the checkpoint claim owner" do
    task = MaintenanceTask.create!(
      definition_key: "agents_backfill",
      task_key: "spec:maintenance-job-claim",
      state: "running",
      recurrence: "one_off",
      category: "backfill",
      title: "Backfill agent records",
      summary: "Backfill missing Agent rows.",
      trigger_kind: "spec",
      trigger_key: "maintenance-job-claim",
      required_role: "admin"
    )
    runner = instance_double(MaintenanceTasks::Runner, call: nil)
    job = described_class.new(task.id, 4)
    allow(MaintenanceTasks::Runner).to receive(:new).and_return(runner)

    job.perform_now

    expect(MaintenanceTasks::Runner).to have_received(:new)
      .with(task, chain_token: 4, claim_owner: job.job_id)
  end
end
