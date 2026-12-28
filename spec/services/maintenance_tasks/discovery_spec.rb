require "rails_helper"

RSpec.describe MaintenanceTasks::Discovery do
  let(:definition) { StubMaintenanceDefinition.new }

  before do
    stub_const("StubMaintenanceDefinition", Class.new(MaintenanceTasks::Definitions::Base) do
      key "stub_backfill"
      title "Stub backfill"
      summary "A stub backfill for discovery specs."
      category "backfill"
      recurrence "one_off"
      required_role "admin"
      concurrency_key "stub_backfill"

      def estimate_total_units = 5
      def pending_reason = "5 rows need backfill."
      def perform_batch(_) = raise NotImplementedError
    end)
    allow(MaintenanceTasks::Registry).to receive(:all).and_return([ definition ])
  end

  it "creates a pending task when a definition reports work" do
    described_class.call

    task = MaintenanceTask.find_by!(definition_key: "stub_backfill")
    expect(task.state).to eq("pending")
    expect(task.task_key).to eq("detector:stub_backfill")
    expect(task.events.last.message).to eq("5 rows need backfill.")
  end

  it "does not create a duplicate detector task when a migration already seeded the one-off" do
    MaintenanceTask.create!(
      definition_key: "stub_backfill",
      task_key: "migration:stub_backfill",
      state: "dismissed",
      recurrence: "one_off",
      category: "backfill",
      title: "Stub backfill",
      summary: "A stub backfill for discovery specs.",
      trigger_kind: "migration",
      trigger_key: "stub_backfill",
      required_role: "admin",
      total_units: 5
    )

    expect { described_class.call }.not_to change(MaintenanceTask, :count)
  end

  it "does not rerun detectors for tasks already running or deliberately dismissed" do
    %w[running dismissed].each do |state|
      task = MaintenanceTask.create!(
        definition_key: "stub_backfill",
        task_key: "detector:stub_backfill",
        state: state,
        recurrence: "one_off",
        category: "backfill",
        title: "Stub backfill",
        summary: "A stub backfill for discovery specs.",
        trigger_kind: "detector",
        trigger_key: "stub_backfill",
        required_role: "admin",
        total_units: 5
      )
      expect(definition).not_to receive(:pending?)

      described_class.call

      expect(task.reload.state).to eq(state)
      task.destroy!
    end
  end

  it "revives a completed detector task when work appears again" do
    task = MaintenanceTask.create!(
      definition_key: "stub_backfill",
      task_key: "detector:stub_backfill",
      state: "succeeded",
      recurrence: "one_off",
      category: "backfill",
      title: "Stub backfill",
      summary: "A stub backfill for discovery specs.",
      trigger_kind: "detector",
      trigger_key: "stub_backfill",
      required_role: "admin",
      total_units: 5,
      completed_units: 5,
      finished_at: 1.hour.ago,
      checkpoint: { "done" => true }
    )

    expect { described_class.call }.not_to change(MaintenanceTask, :count)

    expect(task.reload).to have_attributes(
      state: "pending",
      total_units: 5,
      completed_units: 0,
      finished_at: nil,
      checkpoint: {}
    )
    expect(task.events.last.message).to eq("5 rows need backfill.")
  end

  it "recovers when a racing discovery call already revived the task before our create (RecordInvalid)" do
    task = MaintenanceTask.create!(
      definition_key: "stub_backfill",
      task_key: "detector:stub_backfill",
      state: "succeeded",
      recurrence: "one_off",
      category: "backfill",
      title: "Stub backfill",
      summary: "A stub backfill for discovery specs.",
      trigger_kind: "detector",
      trigger_key: "stub_backfill",
      required_role: "admin",
      total_units: 5,
      completed_units: 5,
      finished_at: 1.hour.ago,
      checkpoint: { "done" => true }
    )

    discovery = described_class.new
    # Simulate the race: our snapshot of "no task yet" is stale by the time we insert,
    # so MaintenanceTask.create! hits the task_key uniqueness *validation* (RecordInvalid),
    # not just the DB's unique index (RecordNotUnique).
    allow(discovery).to receive(:existing_task_for).and_return(nil)

    expect { discovery.call }.not_to raise_error
    expect { discovery.call }.not_to change(MaintenanceTask, :count)

    expect(task.reload).to have_attributes(state: "pending", completed_units: 0, finished_at: nil)
    expect(task.events.last.message).to eq("5 rows need backfill.")
  end

  it "recovers when create! races past validation and hits the DB unique index (RecordNotUnique)" do
    MaintenanceTask.create!(
      definition_key: "stub_backfill",
      task_key: "detector:stub_backfill",
      state: "pending",
      recurrence: "one_off",
      category: "backfill",
      title: "Stub backfill",
      summary: "A stub backfill for discovery specs.",
      trigger_kind: "detector",
      trigger_key: "stub_backfill",
      required_role: "admin",
      total_units: 5
    )

    discovery = described_class.new
    allow(discovery).to receive(:existing_task_for).and_return(nil)
    allow(MaintenanceTask).to receive(:create!).and_raise(
      ActiveRecord::RecordNotUnique.new("Duplicate entry for task_key")
    )

    expect { discovery.call }.not_to raise_error
    expect { discovery.call }.not_to change(MaintenanceTask, :count)
  end

  it "re-raises validation errors unrelated to a duplicate task_key" do
    task = MaintenanceTask.new(definition_key: "stub_backfill", task_key: "detector:stub_backfill")
    task.valid?
    task.errors.clear
    task.errors.add(:title, :blank)
    invalid_error = ActiveRecord::RecordInvalid.new(task)

    discovery = described_class.new
    allow(discovery).to receive(:existing_task_for).and_return(nil)
    allow(MaintenanceTask).to receive(:create!).and_raise(invalid_error)

    expect { discovery.call }.to raise_error(ActiveRecord::RecordInvalid)
  end

  it "marks inactive pending tasks not needed when the definition no longer has work" do
    task = MaintenanceTask.create!(
      definition_key: "stub_backfill",
      task_key: "detector:stub_backfill",
      state: "failed",
      recurrence: "one_off",
      category: "backfill",
      title: "Stub backfill",
      summary: "A stub backfill for discovery specs.",
      trigger_kind: "detector",
      trigger_key: "stub_backfill",
      required_role: "admin",
      total_units: 5,
      completed_units: 4,
      failed_units: 1,
      current_step_key: "repository",
      current_step_title: "Backfill acme/widgets",
      eta_seconds: 120,
      started_at: 1.hour.ago,
      paused_at: 30.minutes.ago,
      last_error: "Runtime failure from an earlier batch",
      checkpoint: { "processed_repository_ids" => [ 1 ], "unresolved_repositories" => [ { "id" => 1 } ] }
    )
    allow(definition).to receive(:pending?).and_return(false)

    described_class.call

    expect(task.reload).to have_attributes(
      state: "not_needed",
      completed_units: 0,
      failed_units: 0,
      current_step_key: nil,
      current_step_title: nil,
      eta_seconds: nil,
      started_at: nil,
      paused_at: nil,
      last_error: nil,
      checkpoint: {}
    )
    expect(task.finished_at).to be_present
  end

  it "retires a revived closure-reason detector after the historical repair has succeeded" do
    closure_definition = MaintenanceTasks::Definitions::JobClosureReasonBackfill.new
    allow(MaintenanceTasks::Registry).to receive(:all).and_return([ closure_definition ])
    MaintenanceTask.create!(
      closure_definition.build_task_attributes(
        trigger_kind: "migration",
        trigger_key: closure_definition.key,
        task_key: "migration:completed-closure-reason-backfill"
      ).merge(state: "succeeded")
    )
    detector = MaintenanceTask.create!(
      closure_definition.build_task_attributes(
        trigger_kind: "detector",
        trigger_key: closure_definition.key,
        task_key: "detector:#{closure_definition.key}"
      ).merge(state: "pending")
    )
    user = Factories.user
    repository = Factories.repository(user: user)
    Factories.job_record(user: user, repository: repository, state: "closed", closure_reason: "cancelled")

    described_class.call

    expect(detector.reload.state).to eq("not_needed")
  end

  it "continues reviving repeatable tasks when new work appears" do
    repeatable_definition = Class.new(StubMaintenanceDefinition) do
      recurrence "repeatable"
    end.new
    allow(MaintenanceTasks::Registry).to receive(:all).and_return([ repeatable_definition ])
    task = MaintenanceTask.create!(
      repeatable_definition.build_task_attributes(
        trigger_kind: "detector",
        trigger_key: repeatable_definition.key,
        task_key: "detector:#{repeatable_definition.key}"
      ).merge(state: "succeeded", completed_units: 5, finished_at: 1.hour.ago)
    )

    described_class.call

    expect(task.reload).to have_attributes(state: "pending", completed_units: 0, finished_at: nil)
  end

  it "marks a chat search repair not needed after eligible messages are rebuilt" do
    prepare_search_tables
    user = Factories.user
    repository = Factories.repository(user: user)
    active_session = ChatSession.create!(repository: repository, user: user)
    active_message = ChatMessage.create!(chat_session: active_session, role: "user", content: { "text" => "eligible repair" })
    deleted_session = ChatSession.create!(repository: repository, user: user)
    ChatMessage.create!(chat_session: deleted_session, role: "user", content: { "text" => "excluded repair" })
    deleted_session.soft_delete_by!(user)
    ChatMessageSearchIndex.insert(active_message)
    ChatMessageSearchIndex.send(:write_metadata, ChatMessageSearchIndex::CONTENT_VERSION_KEY, ChatMessageSearchIndex::CONTENT_VERSION)
    search_definition = MaintenanceTasks::Definitions::SearchDatabaseRebuild.new
    allow(MaintenanceTasks::Registry).to receive(:all).and_return([ search_definition ])
    task = MaintenanceTask.create!(
      search_definition.build_task_attributes(
        trigger_kind: "detector",
        trigger_key: search_definition.key,
        task_key: "detector:#{search_definition.key}"
      ).merge(state: "pending")
    )

    described_class.call

    expect(task.reload.state).to eq("not_needed")
    expect(ChatMessageSearchIndex.search_database_integrity_repair_needed?).to be(false)
  end

  def prepare_search_tables
    SyrusSearchDatabaseTasks.prepare!
    SearchRecord.connection.execute("DELETE FROM chat_message_fts")
    SearchRecord.connection.execute("DELETE FROM chat_search_metadata")
  end
end
