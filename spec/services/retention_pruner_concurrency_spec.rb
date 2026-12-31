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
    contender = Queue.new
    archive_calls = Queue.new
    results = Queue.new
    mysql = Notification.connection.adapter_name == "Mysql2"

    # On SQLite the second archive cannot start until the first commits.
    # Observe contention at the real mutex and preserve its locking semantics.
    unless mysql
      lock = RetentionPruner::FALLBACK_BATCH_LOCK
      allow(lock).to receive(:synchronize).and_wrap_original do |original, &block|
        contender << :contended if lock.locked?
        original.call(&block)
      end
    end

    allow(RetentionArchiver).to receive(:call) do |scope:, **|
      archive_calls << scope.pluck(:id)
      if archive_calls.size == 1
        first_archive_entered << true
        # MySQL must claim another row while the first is still locked.
        event = contender.pop(timeout: 60)
        raise "Second pruner never contended or reached archive" unless event
        expect(event).to eq(mysql ? :archiving : :contended)
      else
        contender << :archiving
      end
    end

    first = ->(_) { results << prune_batch }
    second = lambda do |_|
      raise "First pruner never reached archive" unless first_archive_entered.pop(timeout: 60)
      results << prune_batch
    ensure
      # Release the first transaction promptly if the contender failed or skipped the batch.
      contender << :finished
    end
    run_concurrent_writers([ first, second ], timeout: 125)

    archived_ids = archive_calls.size.times.flat_map { archive_calls.pop }
    expect(archived_ids).to contain_exactly(*notifications.map(&:id))
    expect(results.size.times.map { results.pop }).to contain_exactly(1, 1)
    expect(Notification.where(id: notifications.map(&:id))).to be_empty
  end

  def prune_batch
    RetentionPruner.call(
      scope: Notification.prunable,
      retention_key: :run_diagnostic,
      cutoff: Notification.retention_cutoff,
      batch_size: 1,
      max_batches: 1
    )
  end
end
