require "rails_helper"

RSpec.describe MaintenanceTaskRunJob do
  it "uses its stable Active Job id as the checkpoint claim owner" do
    task = MaintenanceTask.create!(
      definition_key: "agents_backfill",
      task_key: "spec:maintenance-job-claim",
      state: "running",
      chain_token: 4,
      recurrence: "one_off",
      category: "backfill",
      title: "Backfill agent records",
      summary: "Backfill missing Agent rows.",
      trigger_kind: "spec",
      trigger_key: "maintenance-job-claim",
      required_role: "admin"
    )
    job = described_class.new(task.id, task.chain_token)
    # A redelivered job can resume its own interrupted batch. A different
    # owner on the same chain must leave the checkpoint alone.
    key = MaintenanceTasks::Runner::CHECKPOINT_CLAIM_KEY
    task.update!(checkpoint: { key => {
      "id" => SecureRandom.uuid, "owner" => job.job_id, "after_id" => 0, "chain_token" => task.chain_token
    } })

    described_class.perform_now(task.id, task.chain_token)
    expect(task.reload.checkpoint.dig(key, "owner")).to eq(job.job_id)

    job.perform_now

    expect(task.reload.checkpoint).not_to have_key(key)
    expect(task.state).to eq("succeeded")
  end
end
