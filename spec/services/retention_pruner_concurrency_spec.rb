require "rails_helper"

RSpec.describe "RetentionPruner concurrency" do
  self.use_transactional_tests = false

  before do
    Notification.delete_all
    @user = Factories.user
  end

  after do
    Notification.delete_all
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "gives overlapping pruners ownership of distinct batches" do
    notifications = 2.times.map do |index|
      Notification.create!(user: @user, kind: "job_failed", body: "Old #{index}", created_at: 31.days.ago)
    end
    first_archive_entered = Queue.new
    release_first_archive = Queue.new
    archive_calls = Queue.new
    call_count = 0
    call_count_lock = Mutex.new

    allow(RetentionArchiver).to receive(:call) do |scope:, **|
      archive_calls << scope.pluck(:id)
      first = call_count_lock.synchronize do
        call_count += 1
        call_count == 1
      end
      if first
        first_archive_entered << true
        release_first_archive.pop
      end
    end

    errors = Queue.new
    results = Queue.new
    first = prune_in_thread(errors, results)
    raise "First pruner never reached archive" unless first_archive_entered.pop(timeout: 60)
    started = Queue.new
    second = prune_in_thread(errors, results, started: started)

    # SQLite serializes batches, while MySQL can finish the other batch
    # under SKIP LOCKED. Keep the first claim until the contender blocks or finishes.
    begin
      raise "Second pruner never acquired a connection" unless started.pop(timeout: 60)
      Timeout.timeout(60, RuntimeError, "Second pruner never blocked or finished") do
        Thread.pass while second.status == "run"
      end
    ensure
      release_first_archive << true
    end
    [ first, second ].each(&:join)
    raise errors.pop unless errors.empty?

    archived_ids = archive_calls.size.times.flat_map { archive_calls.pop }
    expect(archived_ids).to contain_exactly(*notifications.map(&:id))
    expect(results.size.times.map { results.pop }).to contain_exactly(1, 1)
    expect(Notification.where(id: notifications.map(&:id))).to be_empty
  end

  def prune_in_thread(errors, results, started: nil)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        started&.push(true)
        results << RetentionPruner.call(
          scope: Notification.prunable,
          retention_key: :run_diagnostic,
          cutoff: Notification.retention_cutoff,
          batch_size: 1,
          max_batches: 1
        )
      rescue StandardError => e
        errors << e
      end
    end
  end
end
