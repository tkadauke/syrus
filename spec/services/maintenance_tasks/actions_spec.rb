require "rails_helper"

RSpec.describe MaintenanceTasks::Actions do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:definition) { MaintenanceTasks::Registry.fetch("agents_backfill") }
  let(:task) do
    attributes = definition.build_task_attributes(trigger_kind: "spec", trigger_key: "actions", task_key: "spec:agents_backfill")
    MaintenanceTask.create!(attributes.merge(state: "pending", total_units: 3))
  end

  before { admin }

  it "starts a pending task and records an audit event" do
    expect { described_class.start!(task, user: admin) }
      .to have_enqueued_job(MaintenanceTaskRunJob).with(task.id, 1)

    expect(task.reload.state).to eq("running")
    expect(task.started_at).to be_present
    expect(task.batch_size).to eq(definition.batch_size)
    expect(task.max_parallelism).to eq(definition.max_parallelism)
    expect(task.requested_by_user).to eq(admin)
    expect(task.events.last.message).to eq("Started by #{admin.display_name}.")
  end

  it "keeps dismissed one-off tasks resumable" do
    described_class.dismiss!(task, user: admin)

    expect(task.reload.state).to eq("dismissed")

    expect { described_class.start!(task, user: admin) }
      .to have_enqueued_job(MaintenanceTaskRunJob).with(task.id, 1)

    expect(task.reload.state).to eq("running")
    expect(task.dismissed_at).to be_nil
  end

  it "defers work detection to the maintenance worker" do
    task.update!(
      state: "failed",
      completed_units: 1,
      failed_units: 1,
      current_step_key: "retire",
      current_step_title: "Retire stale insight cards",
      last_error: "RuntimeError: stale error"
    )
    scans = []
    track = lambda do |*, payload|
      sql = payload[:sql]
      scans << sql if payload[:name] != "SCHEMA" && sql.match?(/\bCOUNT\s*\(.*\b(?:runs|chat_sessions|spawned_processes|design_doc_agent_runs)\b/i)
    end

    ActiveSupport::Notifications.subscribed(track, "sql.active_record") do
      expect { described_class.start!(task, user: admin) }
        .to have_enqueued_job(MaintenanceTaskRunJob).with(task.id, 1)
    end

    expect(task.reload).to have_attributes(
      state: "running",
      total_units: 3,
      completed_units: 1,
      failed_units: 1,
      current_step_key: "retire",
      current_step_title: "Retire stale insight cards",
      last_error: nil
    )
    expect(scans).to be_empty
    expect(task.events.last.message).to eq("Started by #{admin.display_name}.")
  end

  it "pauses and resumes a running task" do
    described_class.start!(task, user: admin)
    described_class.pause!(task, user: admin)

    expect(task.reload.state).to eq("paused")
    expect(task.paused_at).to be_present

    expect { described_class.resume!(task, user: admin) }
      .to have_enqueued_job(MaintenanceTaskRunJob).with(task.id, 2)

    expect(task.reload.state).to eq("running")
  end

  it "preserves completed progress on resume" do
    task.update!(
      state: "paused",
      total_units: 40,
      completed_units: 60,
      checkpoint: { "after_id" => 60 }
    )

    described_class.resume!(task, user: admin)

    expect(task.reload).to have_attributes(
      state: "running",
      completed_units: 60,
      total_units: 40,
      checkpoint: { "after_id" => 60 }
    )
  end
end
