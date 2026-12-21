require "rails_helper"

RSpec.describe "Maintenance batch-chain formal conformance", :ci_only do
  self.use_transactional_tests = false

  class FormalMaintenanceBatchDefinition < MaintenanceTasks::Definitions::Base
    attr_accessor :before_process
    attr_reader :windows

    def initialize
      @windows = []
      @mutex = Mutex.new
    end

    def estimate_total_units = 3

    def perform_batch(task)
      after_id = task.checkpoint.to_h["after_id"].to_i
      before_process&.call
      @mutex.synchronize { @windows << after_id }
      task.checkpoint = task.checkpoint.to_h.merge("after_id" => after_id + 1)
      Result.new(done: false, processed: 1, failed: 0, message: "Processed one.", level: "progress")
    end
  end

  it "keeps one claimed window through pause, resume, cancel, and delayed runners" do
    admin = User.create!(
      email_address: "formal-maintenance-admin@example.test",
      password: "password",
      password_confirmation: "password",
      global_role: "admin"
    )
    definition = FormalMaintenanceBatchDefinition.new
    task = MaintenanceTask.create!(
      definition_key: "formal_batch_chain", task_key: "spec:formal-batch-chain",
      state: "running", recurrence: "one_off", category: "cleanup",
      title: "Formal batch chain", summary: "Exercises interleaved chain ownership.",
      trigger_kind: "spec", trigger_key: "formal-batch-chain", required_role: "admin",
      total_units: 3, batch_size: 1, max_parallelism: 1, chain_token: 1
    )
    allow(MaintenanceTasks::Registry).to receive(:fetch).with("formal_batch_chain").and_return(definition)
    allow_any_instance_of(MaintenanceTasks::Runner).to receive(:database_busy?).and_return(false)

    batch_started = Queue.new
    release_batch = Queue.new
    competing_done = Queue.new
    definition.before_process = lambda do
      batch_started << true
      release_batch.pop
    end

    callers = [
      lambda do |barrier|
        barrier.wait(:start)
        MaintenanceTasks::Runner.new(MaintenanceTask.find(task.id), chain_token: 1, claim_owner: "original").call
      end,
      lambda do |barrier|
        barrier.wait(:start)
        batch_started.pop
        duplicate = MaintenanceTasks::Runner.new(MaintenanceTask.find(task.id), chain_token: 1, claim_owner: "duplicate")
        allow(duplicate).to receive(:claim_owner_live?).with("original").and_return(true)
        duplicate.call
        competing_done << true
      end,
      lambda do |barrier|
        barrier.wait(:start)
        batch_started.pop
        current = MaintenanceTask.find(task.id)
        MaintenanceTasks::Actions.pause!(current, user: admin)
        MaintenanceTasks::Actions.resume!(current, user: admin)
        MaintenanceTasks::Actions.cancel!(current, user: admin)
        competing_done << true
        2.times { competing_done.pop }
        release_batch << true
      end
    ]

    # Both competitors need to observe that the original runner is inside its
    # claimed batch, so publish one start signal for each of them.
    definition.before_process = lambda do
      2.times { batch_started << true }
      release_batch.pop
    end

    cleanup = lambda do
      task.destroy! if task.persisted?
      complete_memory_offboarding!(admin) if admin.persisted?
    end
    run_concurrent_writers(callers, timeout: 10, cleanup:) do
      MaintenanceTasks::Runner.new(task.reload, chain_token: 1, claim_owner: "delayed-old").call
      MaintenanceTasks::Runner.new(task.reload, chain_token: 2, claim_owner: "delayed-resume").call

      expect(definition.windows).to eq([ 0 ])
      expect(task.reload).to have_attributes(
        state: "cancelled", chain_token: 2, completed_units: 1,
        checkpoint: { "after_id" => 1 }
      )
    end
  end
end
