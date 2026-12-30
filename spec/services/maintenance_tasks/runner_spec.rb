require "rails_helper"

RSpec.describe MaintenanceTasks::Runner do
  include ActiveSupport::Testing::TimeHelpers
  include LandedCommitHistory

  before { allow(MaintenanceTasks::Registry).to receive(:fetch).and_call_original }

  class SpecDirtyStepMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_dirty_step"
    title "Spec dirty step"
    summary "Exercises dirty step progress handling."
    category "cleanup"
    recurrence "one_off"
    required_role "admin"

    def estimate_total_units = 1

    def perform_batch(task)
      task.current_step_key = "retire"
      task.current_step_title = "Retire stale cards"
      Result.new(done: true, processed: 1, failed: 0, message: "Done.", level: "info")
    end
  end

  class SpecProgressRepairMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_progress_repair"
    title "Spec progress repair"
    summary "Exercises progress accounting repair."
    category "cleanup"
    recurrence "one_off"
    required_role "admin"

    def estimate_total_units = 3

    def perform_batch(task)
      task.current_step_key = "repair"
      task.current_step_title = "Repair progress"
      Result.new(done: false, processed: 1, failed: 0, message: "Processed one.", level: "progress")
    end
  end

  class SpecDoneWithFailureMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_done_with_failure"
    title "Spec done with failure"
    summary "Exercises terminal failure accounting."
    category "cleanup"
    recurrence "one_off"
    required_role "admin"

    def estimate_total_units = 1

    def perform_batch(_task)
      Result.new(done: true, processed: 1, failed: 1, message: "One item still failed.", level: "warning")
    end
  end

  class SpecDoneWithNonBlockingFailureMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_done_with_non_blocking_failure"
    title "Spec done with non-blocking failure"
    summary "Exercises non-blocking terminal failure accounting."
    category "cleanup"
    recurrence "one_off"
    required_role "admin"

    def estimate_total_units = 1

    def perform_batch(_task)
      Result.new(
        done: true,
        processed: 1,
        failed: 1,
        message: "One item was skipped.",
        level: "warning",
        non_blocking_failures: true
      )
    end
  end

  class SpecPacedMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_paced"
    title "Spec paced"
    summary "Exercises pacing between batches."
    category "backfill"
    recurrence "one_off"
    required_role "admin"
    pause_between_batches 2

    def estimate_total_units = 10

    def perform_batch(_task)
      Result.new(done: false, processed: 1, failed: 0, message: "Processed one.", level: "progress")
    end
  end

  class SpecChainMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_chain"
    title "Spec chain"
    summary "Exercises single-chain checkpoint handling."
    category "cleanup"
    recurrence "one_off"
    required_role "admin"

    attr_reader :after_ids
    attr_accessor :before_process

    def initialize
      @after_ids = []
    end

    def estimate_total_units = 3

    def perform_batch(task)
      after_id = task.checkpoint.to_h["after_id"].to_i
      before_process&.call(task)
      @after_ids << after_id
      task.checkpoint = task.checkpoint.to_h.merge("after_id" => after_id + 1)
      Result.new(done: false, processed: 1, failed: 0, message: "Processed one.", level: "progress")
    end
  end

  it "claims a checkpoint window before running side effects" do
    definition = SpecChainMaintenanceDefinition.new
    task = MaintenanceTask.create!(
      definition_key: "spec_chain", task_key: "spec:claimed-chain", state: "running", recurrence: "one_off",
      category: "cleanup", title: "Spec chain", summary: "Exercises window claims.",
      trigger_kind: "spec", trigger_key: "claimed-chain", required_role: "admin", total_units: 3,
      batch_size: 1, max_parallelism: 1, chain_token: 1
    )
    allow(MaintenanceTasks::Registry).to receive(:fetch).with("spec_chain").and_return(definition)
    allow_any_instance_of(described_class).to receive(:database_busy?).and_return(false)

    definition.before_process = ->(running_task) do
      definition.before_process = nil
      described_class.new(MaintenanceTask.find(running_task.id), chain_token: 1).call
    end

    described_class.new(task, chain_token: 1).call

    expect(definition.after_ids).to eq([ 0 ])
    expect(task.reload).to have_attributes(completed_units: 1, checkpoint: { "after_id" => 1 })
  end

  it "finishes an owned window before handing off to a resumed chain" do
    admin = Factories.user(admin: true)
    definition = SpecChainMaintenanceDefinition.new
    task = MaintenanceTask.create!(
      definition_key: "spec_chain", task_key: "spec:in-flight-chain", state: "running", recurrence: "one_off",
      category: "cleanup", title: "Spec chain", summary: "Exercises in-flight handoff.",
      trigger_kind: "spec", trigger_key: "in-flight-chain", required_role: "admin", total_units: 3,
      batch_size: 1, max_parallelism: 1, chain_token: 1
    )
    allow(MaintenanceTasks::Registry).to receive(:fetch).with("spec_chain").and_return(definition)
    allow_any_instance_of(described_class).to receive(:database_busy?).and_return(false)

    definition.before_process = ->(running_task) do
      definition.before_process = nil
      MaintenanceTasks::Actions.pause!(running_task, user: admin)
      MaintenanceTasks::Actions.resume!(running_task, user: admin)
      resumed_runner = described_class.new(MaintenanceTask.find(running_task.id), chain_token: 2, claim_owner: "resumed-job")
      allow(resumed_runner).to receive(:claim_owner_live?).with("original-job").and_return(true)
      resumed_runner.call
    end

    described_class.new(task, chain_token: 1, claim_owner: "original-job").call

    expect(definition.after_ids).to eq([ 0 ])
    expect(task.reload).to have_attributes(
      state: "running", chain_token: 2, completed_units: 1, checkpoint: { "after_id" => 1 }
    )
    expect(MaintenanceTaskRunJob).to have_been_enqueued.with(task.id, 2).at_least(:once)
  end

  it "lets a retried job resume its own durable claim" do
    definition = SpecChainMaintenanceDefinition.new
    task = MaintenanceTask.create!(
      definition_key: "spec_chain", task_key: "spec:retried-claim", state: "running", recurrence: "one_off",
      category: "cleanup", title: "Spec chain", summary: "Exercises claim recovery.",
      trigger_kind: "spec", trigger_key: "retried-claim", required_role: "admin", total_units: 3,
      batch_size: 1, max_parallelism: 1, chain_token: 1,
      checkpoint: {
        MaintenanceTasks::Runner::CHECKPOINT_CLAIM_KEY => {
          "id" => "durable-claim", "owner" => "retried-job", "after_id" => 0, "chain_token" => 1
        }
      }
    )
    allow(MaintenanceTasks::Registry).to receive(:fetch).with("spec_chain").and_return(definition)
    allow_any_instance_of(described_class).to receive(:database_busy?).and_return(false)

    described_class.new(task, chain_token: 1, claim_owner: "retried-job").call

    expect(definition.after_ids).to eq([ 0 ])
    expect(task.reload).to have_attributes(completed_units: 1, checkpoint: { "after_id" => 1 })
  end

  it "replaces a superseded claim after its owner is no longer live" do
    admin = Factories.user(admin: true)
    definition = SpecChainMaintenanceDefinition.new
    task = MaintenanceTask.create!(
      definition_key: "spec_chain", task_key: "spec:abandoned-claim", state: "paused", recurrence: "one_off",
      category: "cleanup", title: "Spec chain", summary: "Exercises abandoned claim recovery.",
      trigger_kind: "spec", trigger_key: "abandoned-claim", required_role: "admin", total_units: 3,
      batch_size: 1, max_parallelism: 1, chain_token: 1,
      checkpoint: {
        MaintenanceTasks::Runner::CHECKPOINT_CLAIM_KEY => {
          "id" => "abandoned-claim", "owner" => "abandoned-job", "after_id" => 0, "chain_token" => 1
        }
      }
    )
    allow(MaintenanceTasks::Registry).to receive(:fetch).with("spec_chain").and_return(definition)
    allow_any_instance_of(described_class).to receive(:database_busy?).and_return(false)
    MaintenanceTasks::Actions.resume!(task, user: admin)
    live_owner_runner = described_class.new(task.reload, chain_token: 2, claim_owner: "first-resumed-job")
    allow(live_owner_runner).to receive(:claim_owner_live?).with("abandoned-job").and_return(true)

    freeze_time do
      expect { live_owner_runner.call }.to have_enqueued_job(MaintenanceTaskRunJob)
        .with(task.id, 2).at(described_class::CLAIM_RETRY_DELAY.from_now)
    end

    expect(definition.after_ids).to be_empty

    resumed_runner = described_class.new(task.reload, chain_token: 2, claim_owner: "delayed-resumed-job")
    allow(resumed_runner).to receive(:claim_owner_live?).with("abandoned-job").and_return(false)

    resumed_runner.call

    expect(definition.after_ids).to eq([ 0 ])
    expect(task.reload).to have_attributes(
      state: "running", chain_token: 2, completed_units: 1, checkpoint: { "after_id" => 1 }
    )
  end

  it "recognizes a claim owner with a live Solid Queue execution" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    process = SolidQueue::Process.create!(
      hostname: "maintenance-worker", kind: "Worker", name: "maintenance-worker-1",
      pid: 123, last_heartbeat_at: Time.current, metadata: {}
    )
    queue_job = SolidQueue::Job.create!(
      active_job_id: "live-owner", class_name: "MaintenanceTaskRunJob",
      queue_name: "low_priority_maintenance", arguments: "{}",
      created_at: Time.current, updated_at: Time.current
    )
    SolidQueue::ClaimedExecution.create!(job: queue_job, process: process, created_at: Time.current)
    definition = SpecChainMaintenanceDefinition.new
    allow(MaintenanceTasks::Registry).to receive(:fetch).with(definition.key).and_return(definition)
    task = MaintenanceTask.create!(definition.build_task_attributes(
      trigger_kind: "spec", trigger_key: definition.key, task_key: "spec:live-claim"
    ).merge(state: "running", chain_token: 2, checkpoint: {
      described_class::CHECKPOINT_CLAIM_KEY => { "id" => "claim", "owner" => "live-owner", "chain_token" => 1 }
    }))

    expect { described_class.new(task).call }.to have_enqueued_job(MaintenanceTaskRunJob).with(task.id, 2)
    expect(task.reload.completed_units).to eq(0)

    process.destroy!
    described_class.new(task).call
    expect(task.reload.completed_units).to eq(1)
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  it "lets only the resumed chain process the next checkpoint window" do
    admin = Factories.user(admin: true)
    definition = SpecChainMaintenanceDefinition.new
    task = MaintenanceTask.create!(
      definition_key: "spec_chain", task_key: "spec:chain", state: "running", recurrence: "one_off",
      category: "cleanup", title: "Spec chain", summary: "Exercises chain ownership.",
      trigger_kind: "spec", trigger_key: "chain", required_role: "admin", total_units: 3,
      batch_size: 1, max_parallelism: 1, chain_token: 1
    )
    allow(MaintenanceTasks::Registry).to receive(:fetch).with("spec_chain").and_return(definition)
    allow_any_instance_of(described_class).to receive(:database_busy?).and_return(false)

    MaintenanceTaskRunJob.perform_now(task.id, 1)
    MaintenanceTasks::Actions.pause!(task, user: admin)
    MaintenanceTasks::Actions.resume!(task, user: admin)

    MaintenanceTaskRunJob.perform_now(task.id, 1)
    MaintenanceTaskRunJob.perform_now(task.id, 2)

    expect(definition.after_ids).to eq([ 0, 1 ])
    expect(task.reload).to have_attributes(completed_units: 2, checkpoint: hash_including("after_id" => 2))
  end

  # Regression: batches re-enqueued with no pause ran a ~50 million row
  # backfill back-to-back, held MySQL at its memory limit, and took
  # production down.
  describe "pacing between batches" do
    let(:definition) { SpecPacedMaintenanceDefinition.new }
    let(:task) do
      MaintenanceTask.create!(
        definition_key: "spec_paced", task_key: "spec_paced", trigger_kind: "manual", trigger_key: "spec_paced",
        title: "Spec paced", summary: "Exercises pacing.", category: "backfill", recurrence: "one_off",
        required_role: "admin", state: "running", total_units: 10, completed_units: 0, failed_units: 0,
        batch_size: 1, max_parallelism: 1, checkpoint: {}
      )
    end

    before { allow(MaintenanceTasks::Registry).to receive(:fetch).with("spec_paced").and_return(definition) }

    it "waits the definition's pause before the next batch" do
      allow_any_instance_of(described_class).to receive(:database_busy?).and_return(false)

      freeze_time do
        expect { described_class.new(task).call }.to have_enqueued_job(MaintenanceTaskRunJob)
          .with(task.id, task.chain_token).at(2.seconds.from_now)
      end
    end

    it "steps aside for a minute while the database is busy" do
      allow_any_instance_of(described_class).to receive(:database_busy?).and_return(true)

      freeze_time do
        expect { described_class.new(task).call }.to have_enqueued_job(MaintenanceTaskRunJob)
          .with(task.id, task.chain_token).at(1.minute.from_now)
      end
    end
  end

  it "persists step progress when the definition mutates the task before locking" do
    task = MaintenanceTask.create!(
      definition_key: "spec_dirty_step",
      task_key: "spec:dirty-step",
      state: "running",
      recurrence: "one_off",
      category: "cleanup",
      title: "Spec dirty step",
      summary: "Exercises dirty step progress handling.",
      trigger_kind: "spec",
      trigger_key: "dirty-step",
      required_role: "admin",
      total_units: 1
    )

    allow(MaintenanceTasks::Registry).to receive(:fetch)
      .with("spec_dirty_step")
      .and_return(SpecDirtyStepMaintenanceDefinition.new)

    described_class.new(task).call

    expect(task.reload).to have_attributes(
      state: "succeeded",
      completed_units: 1,
      current_step_key: "retire",
      current_step_title: "Retire stale cards",
      last_error: nil
    )
    expect(task.events.last).to have_attributes(
      level: "info",
      step_key: "retire",
      step_title: "Retire stale cards",
      message: "Done."
    )
  end

  it "repairs stale totals when completed progress already exceeds total units" do
    task = MaintenanceTask.create!(
      definition_key: "spec_progress_repair",
      task_key: "spec:progress-repair",
      state: "running",
      recurrence: "one_off",
      category: "cleanup",
      title: "Spec progress repair",
      summary: "Exercises progress accounting repair.",
      trigger_kind: "spec",
      trigger_key: "progress-repair",
      required_role: "admin",
      total_units: 40,
      completed_units: 60
    )

    allow(MaintenanceTasks::Registry).to receive(:fetch)
      .with("spec_progress_repair")
      .and_return(SpecProgressRepairMaintenanceDefinition.new)

    described_class.new(task).call

    expect(task.reload).to have_attributes(
      state: "running",
      completed_units: 61,
      total_units: 64
    )
  end

  it "does not mark a done batch with blocking failures as succeeded" do
    task = MaintenanceTask.create!(
      definition_key: "spec_done_with_failure",
      task_key: "spec:done-with-failure",
      state: "running",
      recurrence: "one_off",
      category: "cleanup",
      title: "Spec done with failure",
      summary: "Exercises terminal failure accounting.",
      trigger_kind: "spec",
      trigger_key: "done-with-failure",
      required_role: "admin",
      total_units: 1
    )

    allow(MaintenanceTasks::Registry).to receive(:fetch)
      .with("spec_done_with_failure")
      .and_return(SpecDoneWithFailureMaintenanceDefinition.new)

    described_class.new(task).call

    expect(task.reload).to have_attributes(
      state: "failed",
      completed_units: 1,
      failed_units: 1,
      last_error: "One item still failed."
    )
  end

  it "allows a done batch to succeed when failures are explicitly non-blocking" do
    task = MaintenanceTask.create!(
      definition_key: "spec_done_with_non_blocking_failure",
      task_key: "spec:done-with-non-blocking-failure",
      state: "running",
      recurrence: "one_off",
      category: "cleanup",
      title: "Spec done with non-blocking failure",
      summary: "Exercises non-blocking terminal failure accounting.",
      trigger_kind: "spec",
      trigger_key: "done-with-non-blocking-failure",
      required_role: "admin",
      total_units: 1
    )

    allow(MaintenanceTasks::Registry).to receive(:fetch)
      .with("spec_done_with_non_blocking_failure")
      .and_return(SpecDoneWithNonBlockingFailureMaintenanceDefinition.new)

    described_class.new(task).call

    expect(task.reload).to have_attributes(
      state: "succeeded",
      completed_units: 1,
      failed_units: 1,
      last_error: nil
    )
  end

  it "clears stale failed units when a terminal landed-commit backfill has no retryable unresolved repositories" do
    definition = MaintenanceTasks::Definitions::LandedCommitsBackfill.new
    attributes = definition.build_task_attributes(
      trigger_kind: "spec", trigger_key: definition.key,
      task_key: "spec:landed-commits-backfill-complete-after-irrecoverable-skips"
    )
    task = MaintenanceTask.create!(attributes.merge(
      state: "running", total_units: 28, completed_units: 26, failed_units: 1_452,
      checkpoint: {
        "processed_repository_ids" => [ 1, 2 ],
        "unresolved_repositories" => [],
        "irrecoverable_repositories" => [
          {
            "id" => 2,
            "slug" => "example/project",
            "errors" => 2,
            "failure_details" => [
              {
                "landable_type" => "MergeTrain",
                "landable_id" => 12,
                "exception_class" => "Jobs::LandedCommitsBackfill::IrrecoverableHistoryError",
                "message" => "could not match historical merge-train commits"
              }
            ],
            "failure_details_omitted" => 0
          }
        ]
      }
    ))

    described_class.new(task).call

    expect(task.reload).to have_attributes(
      state: "succeeded",
      completed_units: 28,
      total_units: 28,
      failed_units: 0,
      eta_seconds: 0,
      last_error: nil
    )
    expect(task.progress_percent).to eq(100)
    expect(task.finished_at).to be_present
    expect(task.checkpoint["unresolved_repositories"]).to be_empty
    expect(task.checkpoint["irrecoverable_repositories"]).to contain_exactly(
      hash_including("slug" => "example/project")
    )
    expect(task.events.last).to have_attributes(
      level: "info",
      message: "Landed commit backfill is complete."
    )
  end

  class SpecCheckpointProgressMaintenanceDefinition < MaintenanceTasks::Definitions::Base
    key "spec_checkpoint_progress"
    title "Spec checkpoint progress"
    summary "Exercises checkpoint persistence across sequential batches."
    category "cleanup"
    recurrence "one_off"
    required_role "admin"

    def estimate_total_units = 2

    def perform_batch(task)
      task.current_step_key = "process"
      task.current_step_title = "Process item"

      next_id = (Array(task.checkpoint["processed_ids"]).max || 0) + 1
      task.checkpoint_will_change!
      task.checkpoint["processed_ids"] = Array(task.checkpoint["processed_ids"]) + [ next_id ]

      Result.new(done: next_id >= 2, processed: 1, failed: 0, message: "Processed item #{next_id}.", level: "progress")
    end
  end

  it "persists checkpoint mutations across sequential calls so resumable definitions actually advance" do
    task = MaintenanceTask.create!(
      definition_key: "spec_checkpoint_progress",
      task_key: "spec:checkpoint-progress",
      state: "running",
      recurrence: "one_off",
      category: "cleanup",
      title: "Spec checkpoint progress",
      summary: "Exercises checkpoint persistence across sequential batches.",
      trigger_kind: "spec",
      trigger_key: "checkpoint-progress",
      required_role: "admin",
      total_units: 2
    )

    allow(MaintenanceTasks::Registry).to receive(:fetch)
      .with("spec_checkpoint_progress")
      .and_return(SpecCheckpointProgressMaintenanceDefinition.new)

    described_class.new(task).call
    expect(task.reload.checkpoint["processed_ids"]).to eq([ 1 ])
    expect(task).to have_attributes(current_step_key: "process", current_step_title: "Process item")

    described_class.new(task).call
    expect(task.reload).to have_attributes(
      state: "succeeded",
      checkpoint: hash_including("processed_ids" => [ 1, 2 ]),
      current_step_key: "process",
      current_step_title: "Process item"
    )
  end

  it "advances Definitions::LandedCommitsBackfill to the next candidate repository across sequential runner calls" do
    definition = MaintenanceTasks::Definitions::LandedCommitsBackfill.new
    user = Factories.user(github_token: "ghp_test")
    repository_one = Factories.repository(user: user)
    repository_two = Factories.repository(user: user)
    Factories.job_record(user: user, repository: repository_one, state: "closed", issue_number: 300, pr_number: 301, landed_sha: "sha1")
    Factories.job_record(user: user, repository: repository_two, state: "closed", issue_number: 302, pr_number: 303, landed_sha: "sha2")

    ordered_repository_ids = Repository.where(id: [ repository_one.id, repository_two.id ]).order(:id).pluck(:id)

    task = MaintenanceTask.create!(
      definition.build_task_attributes(trigger_kind: "spec", trigger_key: definition.key,
        task_key: "spec:landed-commits-backfill-runner").merge(state: "running")
    )

    stub_landing_history(repository_one)
    stub_landing_history(repository_two)

    described_class.new(task).call
    expect(task.reload.checkpoint["processed_repository_ids"]).to eq([ ordered_repository_ids.first ])

    described_class.new(task).call
    expect(task.reload.checkpoint["processed_repository_ids"]).to match_array(ordered_repository_ids)
  end

  it "fails Definitions::LandedCommitsBackfill after a pass with unresolved repository errors" do
    definition = MaintenanceTasks::Definitions::LandedCommitsBackfill.new
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository, state: "closed", issue_number: 304, pr_number: 305, landed_sha: "sha3")

    task = MaintenanceTask.create!(
      definition.build_task_attributes(trigger_kind: "spec", trigger_key: definition.key,
        task_key: "spec:landed-commits-backfill-unresolved").merge(state: "running")
    )

    stub_landing_history(repository, git_log: ArgumentError.new("expected 1 commit"))

    described_class.new(task).call
    expect(task.reload).to have_attributes(state: "running", completed_units: 1, failed_units: 1)
    expect(task.checkpoint["unresolved_repositories"]).to contain_exactly(
      hash_including(
        "id" => repository.id,
        "slug" => repository.slug,
        "errors" => 1,
        "failure_details" => [
          hash_including("landable_slug" => job.slug, "exception_class" => "ArgumentError")
        ]
      )
    )
    expect(task.events.last.metadata["unresolved_repositories"]).to contain_exactly(
      hash_including(
        "slug" => repository.slug,
        "failure_details" => [
          hash_including("landable_slug" => job.slug, "message" => "expected 1 commit")
        ]
      )
    )
    expect(task.events.last.metadata["elapsed_seconds"]).to be_present

    expect { described_class.new(task).call }
      .to raise_error(MaintenanceTasks::Definitions::LandedCommitsBackfill::UnresolvedLandingsError)

    expect(task.reload).to have_attributes(
      state: "failed",
      completed_units: 1,
      failed_units: 1
    )
    expect(task.last_error).to include(repository.slug)
    expect(task.checkpoint["retry_unresolved_repository_ids"]).to eq([ repository.id ])

    stub_landing_history(repository, git_log: job.landed_sha)
    task.update!(state: "running", last_error: nil)
    described_class.new(task).call

    expect(task.reload).to have_attributes(state: "running", completed_units: 2, failed_units: 1)
    expect(task.checkpoint["retry_unresolved_repository_ids"]).to be_empty
    expect(task.checkpoint["unresolved_repositories"]).to be_empty
  end
end
