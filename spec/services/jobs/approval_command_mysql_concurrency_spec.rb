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

  def approval_transitions
    StateTransition.for_subject(@job).where(from_state: "implemented", to_state: "approved")
  end

  it "records one transition, evidence row, propagation, and landing attempt for ordinary approval" do
    result = described_class.call(job: Job.find(@job.id), user: @user)

    expect(result).to have_attributes(status: :approved)
    expect(@job.reload).to be_approved
    expect(@job.job_approvals.where(user: @user).count).to eq(1)
    expect(approval_transitions.count).to eq(1)
    expect(Job::ApprovalPropagator).to have_received(:approve).once
    expect(LandingQueueProcessor).to have_received(:try_land!).once
    expect(@job.workflows.where(trigger_kind: "auto_merge")).to be_empty
  end

  it "serializes double submission into one transition, one evidence row, and one landing attempt" do
    @job.update!(
      pr_number: @job.issue_number,
      github_mergeable_state: "clean",
      mergeability_checked_at: Time.current
    )
    allow(LandingQueueProcessor).to receive(:try_land!).and_call_original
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
    expect(@job.reload).to be_landing
    expect(@job.job_approvals.where(user: @user).count).to eq(1)
    expect(approval_transitions.count).to eq(1)
    expect(Job::ApprovalPropagator).to have_received(:approve).once
    expect(LandingQueueProcessor).to have_received(:try_land!).once
    expect(@job.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
  end

  it "returns one durable receipt when a stale client retries after losing the committed response" do
    stale_client = Job.find(@job.id)

    described_class.call(job: Job.find(@job.id), user: @user)
    retry_receipt = described_class.call(job: stale_client, user: @user)

    expect(retry_receipt).to have_attributes(status: :already_applied)
    expect(retry_receipt.job).to be_approved
    expect(@job.job_approvals.where(user: @user).count).to eq(1)
    expect(approval_transitions.count).to eq(1)
    expect(Job::ApprovalPropagator).to have_received(:approve).once
    expect(LandingQueueProcessor).to have_received(:try_land!).once
    expect(@job.workflows.where(trigger_kind: "auto_merge")).to be_empty
  end

  it "serializes approval followed by competing feedback withdrawal without duplicating evidence or landing" do
    approval_committed = Queue.new
    release_approval = Queue.new
    withdrawal_started = Queue.new
    results = Queue.new

    approver = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Job.transaction do
          results << described_class.call(job: Job.find(@job.id), user: @user, perform_side_effects: false)
          approval_committed << true
          release_approval.pop
        end
      end
    rescue StandardError => e
      results << e
    end
    approval_committed.pop

    withdrawer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        withdrawal_started << true
        locked_job = Job.find(@job.id)
        locked_job.with_lock do
          locked_job.reload(lock: true)
          locked_job.unapprove!
        end
      end
    rescue StandardError => e
      results << e
    end
    withdrawal_started.pop
    release_approval << true
    approver.join
    withdrawer.join

    expect(results.pop).to have_attributes(status: :approved)
    expect(@job.reload).to be_implemented
    expect(@job).to be_approval_withdrawn
    expect(@job.job_approvals.where(user: @user).count).to eq(1)
    expect(approval_transitions.count).to eq(1)
    expect(described_class.applied?(job: @job, user: @user)).to be(false)
    expect(LandingQueueProcessor).not_to have_received(:try_land!)
    expect(@job.workflows.where(trigger_kind: "auto_merge")).to be_empty
  ensure
    release_approval << true if approver&.alive?
    approver&.join
    withdrawer&.join
  end

  it "reads back durable landing state when landing wins the response race" do
    allow(LandingQueueProcessor).to receive(:try_land!) do |approved_job|
      landing_job = Job.find(approved_job.id)
      landing_job.with_lock do
        landing_job.start_landing!
        landing_job.save!
      end
      nil
    end

    result = described_class.call(job: Job.find(@job.id), user: @user)

    expect(result).to have_attributes(status: :approved)
    expect(result.job).to be_landing
    expect(@job.reload).to be_landing
    expect(@job.job_approvals.where(user: @user).count).to eq(1)
    expect(approval_transitions.count).to eq(1)
    expect(StateTransition.for_subject(@job).where(from_state: "approved", to_state: "landing").count).to eq(1)
    expect(LandingQueueProcessor).to have_received(:try_land!).once
    expect(@job.workflows.where(trigger_kind: "auto_merge")).to be_empty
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
