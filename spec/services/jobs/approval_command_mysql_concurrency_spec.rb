require "rails_helper"

RSpec.describe Jobs::ApprovalCommand, "MySQL concurrency", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"

    @user = Factories.user
    @repository = Factories.repository(user: @user, auto_merge_enabled: true)
    @job = Factories.job_record(user: @user, repository: @repository, state: "implemented")
    allow(Job::ApprovalPropagator).to receive(:approve).and_return(
      Job::ApprovalPropagator::Result.new(message: nil, status: :skipped)
    )
    allow(LandingQueueProcessor).to receive(:try_land!).and_return(nil)
  end

  after do
    next unless @job

    @job.destroy!
    @repository.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "serializes double submission into one transition, one evidence row, and one propagation" do
    barrier = Queue.new
    release = Queue.new
    results = Queue.new
    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier << true
          release.pop
          results << described_class.call(job: Job.find(@job.id), user: @user)
        end
      rescue StandardError => e
        results << e
      end
    end
    2.times { barrier.pop }
    2.times { release << true }
    threads.each(&:join)

    receipts = 2.times.map { results.pop }
    expect(receipts).to contain_exactly(
      have_attributes(status: :approved),
      have_attributes(status: :already_applied)
    )
    expect(@job.reload).to be_approved
    expect(@job.job_approvals.where(user: @user).count).to eq(1)
    expect(Job::ApprovalPropagator).to have_received(:approve).once
    expect(LandingQueueProcessor).to have_received(:try_land!).twice
  end

  it "returns retryable without evidence or landing when the lock expires before commit" do
    locked = Queue.new
    release = Queue.new
    locker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Job.transaction do
          Job.lock.find(@job.id)
          locked << true
          release.pop
        end
      end
    end
    locked.pop

    result = ActiveRecord::Base.connection_pool.with_connection do |connection|
      connection.execute("SET SESSION innodb_lock_wait_timeout = 1")
      described_class.call(job: Job.find(@job.id), user: @user)
    ensure
      connection.execute("SET SESSION innodb_lock_wait_timeout = 50")
    end

    expect(result).to be_retryable
    expect(@job.reload).to be_implemented
    expect(@job.job_approvals).to be_empty
    expect(LandingQueueProcessor).not_to have_received(:try_land!)
  ensure
    release << true if locker&.alive?
    locker&.join
  end
end
