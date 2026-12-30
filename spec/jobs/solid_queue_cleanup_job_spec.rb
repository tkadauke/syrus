require "rails_helper"

RSpec.describe SolidQueueCleanupJob do
  before { allow(InstanceVersion).to receive(:worker_queue_live?).and_call_original }

  it "clears finished SolidQueue jobs in small bounded batches" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    stub_const("#{described_class}::BATCH_SIZE", 1)
    stub_const("#{described_class}::MAX_BATCHES", 2)
    cutoff = SolidQueue.clear_finished_jobs_after.ago
    newest, oldest, tied, deferred, fresh = [ 1.hour, 2.hours, 2.hours, 2.hours, -1.minute ].map do |age|
      solid_queue_job_without_execution(created_at: cutoff - 1.day).tap do |job|
        job.update!(finished_at: cutoff - age)
      end
    end

    described_class.perform_now

    expect(SolidQueue::Job.where(id: [ oldest, tied ])).to be_empty
    expect(SolidQueue::Job.where(id: [ deferred, newest ])).to contain_exactly(deferred, newest)
    described_class.perform_now
    expect(SolidQueue::Job.where(id: [ deferred, newest ])).to be_empty
    expect(SolidQueue::Job.exists?(fresh.id)).to be(true)
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  it "clears stale ready jobs from obsolete queues in bounded batches" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    stub_const("#{described_class}::BATCH_SIZE", 1)
    stub_const("#{described_class}::MAX_BATCHES", 2)
    stale_ids = 3.times.map do
      solid_queue_job(arguments: {}, created_at: 8.days.ago, queue_name: "default", class_name: "IndexTestCaseSearchJob").id
    end
    fresh = solid_queue_job(arguments: {}, created_at: 1.minute.ago, queue_name: "default", class_name: "IndexTestCaseSearchJob")

    described_class.perform_now

    remaining = SolidQueue::Job.where(id: stale_ids).sole
    expect(SolidQueue::ReadyExecution.where(job_id: stale_ids).sole.job_id).to eq(remaining.id)
    described_class.perform_now
    expect(SolidQueue::Job.where(id: stale_ids)).to be_empty
    expect(SolidQueue::ReadyExecution.where(job_id: stale_ids)).to be_empty
    expect(SolidQueue::ReadyExecution.exists?(job_id: fresh.id)).to be(true)
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  it "keeps one pending WorkflowPhaseAdmissionJob per workflow and step" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!

    travel_to Time.zone.local(2026, 8, 24, 12, 0, 0) do
      keep_workflow = solid_queue_job(arguments: { "arguments" => [ 10153 ] }, created_at: 5.minutes.ago)
      duplicate_workflow = solid_queue_job(arguments: { "arguments" => [ 10153 ] }, created_at: 4.minutes.ago)
      keep_step = solid_queue_job(arguments: { "arguments" => [ 10153, 9 ] }, created_at: 3.minutes.ago)
      duplicate_step = solid_queue_job(arguments: { "arguments" => [ 10153, 9 ] }, created_at: 2.minutes.ago)
      other_workflow = solid_queue_job(arguments: { "arguments" => [ 10154 ] }, created_at: 1.minute.ago)

      described_class.perform_now

      expect(SolidQueue::Job.where(id: [ keep_workflow.id, keep_step.id, other_workflow.id ]).pluck(:id)).to contain_exactly(keep_workflow.id, keep_step.id, other_workflow.id)
      expect(SolidQueue::Job.where(id: [ duplicate_workflow.id, duplicate_step.id ])).to be_empty
      expect(SolidQueue::ReadyExecution.where(job_id: [ duplicate_workflow.id, duplicate_step.id ])).to be_empty
    end
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  it "keeps one pending polling job per class and serialized argument list" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!

    travel_to Time.zone.local(2026, 9, 13, 12, 0, 0) do
      keep_pr = solid_queue_job(
        class_name: "PollPullRequestJob",
        queue_name: "polling",
        arguments: { "arguments" => [ 4795 ] },
        created_at: 5.minutes.ago
      )
      duplicate_pr = solid_queue_job(
        class_name: "PollPullRequestJob",
        queue_name: "polling",
        arguments: { "arguments" => [ 4795 ] },
        created_at: 4.minutes.ago
      )
      other_pr = solid_queue_job(
        class_name: "PollPullRequestJob",
        queue_name: "polling",
        arguments: { "arguments" => [ 4796 ] },
        created_at: 3.minutes.ago
      )
      other_class = solid_queue_job(
        class_name: "PollMergeStateJob",
        queue_name: "polling",
        arguments: { "arguments" => [ 4795 ] },
        created_at: 2.minutes.ago
      )
      non_polling = solid_queue_job(
        class_name: "PollPullRequestJob",
        queue_name: "control_plane",
        arguments: { "arguments" => [ 4795 ] },
        created_at: 1.minute.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: [ keep_pr.id, other_pr.id, other_class.id, non_polling.id ]).pluck(:id))
        .to contain_exactly(keep_pr.id, other_pr.id, other_class.id, non_polling.id)
      expect(SolidQueue::Job.where(id: duplicate_pr.id)).to be_empty
      expect(SolidQueue::ReadyExecution.where(job_id: duplicate_pr.id)).to be_empty
    end
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  describe "orphaned job rows" do
    # A job row with no execution row of any kind is reachable by nothing: no
    # worker claims it, and the finished-job pruner skips it because it never
    # finished. 553,671 of these accumulated in production -- 83% of a table
    # every dispatcher scan reads.
    it "deletes unfinished job rows that have no execution row" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!

      orphan = solid_queue_job_without_execution(created_at: 2.days.ago)
      backed = solid_queue_job(
        class_name: "PollPullRequestJob", queue_name: "polling",
        arguments: { "arguments" => [ 1 ] }, created_at: 2.days.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: orphan.id)).to be_empty
      expect(SolidQueue::Job.where(id: backed.id)).to be_present,
        "a row with a ready execution is live work, not an orphan"
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    # Enqueue is not always one transaction, so a job row can briefly exist
    # with no execution row yet. Deleting those would drop work that was about
    # to run.
    it "leaves a recently created row alone, in case its execution is still on its way" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!

      fresh = solid_queue_job_without_execution(created_at: 5.minutes.ago)

      described_class.perform_now

      expect(SolidQueue::Job.where(id: fresh.id)).to be_present
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    # Walking by id cursor rather than re-filtering from the start each batch
    # is what keeps a run of live rows from stalling the sweep on them.
    it "gets past live rows to reach orphans behind them" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!

      live = Array.new(3) do |i|
        solid_queue_job(
          class_name: "PollPullRequestJob", queue_name: "polling",
          arguments: { "arguments" => [ i ] }, created_at: 2.days.ago
        )
      end
      orphan = solid_queue_job_without_execution(created_at: 2.days.ago)

      stub_const("#{described_class}::ORPHAN_BATCH_SIZE", 2)
      described_class.perform_now

      expect(SolidQueue::Job.where(id: orphan.id)).to be_empty
      expect(SolidQueue::Job.where(id: live.map(&:id))).to match_array(live)
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end
  end

  describe "ready executions stranded on a dead resume queue" do
    # The queue names a worker's storage key. Once that storage is gone nothing
    # advertises the queue, so the row can never be claimed -- and while it sits
    # there it pins syrus_global_queue_oldest_age_seconds, the headline "is
    # Syrus keeping up" number, at an age that only grows. One dead row had the
    # dashboard reporting a 31-hour backlog that did not exist.
    it "deletes a terminal Run's row when no live worker serves its queue" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      dead = "resume-58e4be51-b732-47b8-801b-d5260ae10d6e"
      allow(InstanceVersion).to receive(:worker_queue_live?).with(dead).and_return(false)

      failed_run = run
      failed_run.update!(state: "failed")
      stranded = solid_queue_job(
        class_name: "RunJob", queue_name: dead,
        arguments: { "arguments" => [ failed_run.id ] }, created_at: 2.hours.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: stranded.id)).to be_empty
      expect(SolidQueue::ReadyExecution.where(job_id: stranded.id)).to be_empty
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    it "deletes a terminal Run's row on a dead hostname-specific worker queue" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      dead = "worker-gone"
      allow(InstanceVersion).to receive(:worker_queue_live?).with(dead).and_return(false)
      failed_run = run
      failed_run.update!(state: "failed")
      stranded = solid_queue_job(
        class_name: "RunJob", queue_name: dead,
        arguments: { "arguments" => [ failed_run.id ] }, created_at: 2.hours.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: stranded.id)).to be_empty
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    # WorkEngine::Reconciler owns the queued case -- it re-enqueues the Run onto
    # a live queue. Deleting the row here would race it and strand real work.
    it "leaves a still-queued Run's row for the reconciler to re-enqueue" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      dead = "resume-58e4be51-b732-47b8-801b-d5260ae10d6e"
      allow(InstanceVersion).to receive(:worker_queue_live?).with(dead).and_return(false)

      queued_run = run
      stranded = solid_queue_job(
        class_name: "RunJob", queue_name: dead,
        arguments: { "arguments" => [ queued_run.id ] }, created_at: 2.hours.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: stranded.id)).to be_present
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    it "leaves rows alone while a live worker still serves the queue" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      live = "resume-1b51ff34-d5d2-43ef-94d4-aa4b2440b9c5"
      allow(InstanceVersion).to receive(:worker_queue_live?).with(live).and_return(true)

      failed_run = run
      failed_run.update!(state: "failed")
      kept = solid_queue_job(
        class_name: "RunJob", queue_name: live,
        arguments: { "arguments" => [ failed_run.id ] }, created_at: 2.hours.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: kept.id)).to be_present
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    it "deletes a chat relay refresh after the chat moves to another storage queue" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      dead = "resume-old-storage"
      allow(InstanceVersion).to receive(:worker_queue_live?).with(dead).and_return(false)
      chat = ChatSession.create!(user: user, workspace_storage_key: "current-storage")
      stranded = solid_queue_job(
        class_name: "ChatCodingRelayRefreshJob", queue_name: dead,
        arguments: { "arguments" => [ chat.id ] }, created_at: 2.hours.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: stranded.id)).to be_empty
      expect(SolidQueue::ReadyExecution.where(job_id: stranded.id)).to be_empty
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    it "keeps a chat relay refresh while the chat still owns the dead storage queue" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      dead = "resume-current-storage"
      allow(InstanceVersion).to receive(:worker_queue_live?).with(dead).and_return(false)
      chat = ChatSession.create!(user: user, workspace_storage_key: "current-storage")
      kept = solid_queue_job(
        class_name: "ChatCodingRelayRefreshJob", queue_name: dead,
        arguments: { "arguments" => [ chat.id ] }, created_at: 2.hours.ago
      )

      described_class.perform_now

      expect(SolidQueue::Job.where(id: kept.id)).to be_present
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end
  end

  it "runs frequently enough to spread cleanup work" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("production").fetch("clear_solid_queue_finished_jobs")).to include(
      "class" => "SolidQueueCleanupJob",
      "queue" => "cleanup",
      "schedule" => "every 5 minutes"
    )
  end

  # The absence of an execution row is what makes a job row an orphan, and
  # Solid Queue will not let you create one directly -- SolidQueue::Job creates
  # its ready execution on create. Which is the point: orphans do not come from
  # enqueueing, they come from an execution row being deleted out from under a
  # job row, so the fixture reproduces that rather than a state the writer path
  # can reach.
  def solid_queue_job_without_execution(created_at:, class_name: "IndexTestCaseSearchJob", queue_name: "indexing")
    job = SolidQueue::Job.create!(
      class_name: class_name,
      queue_name: queue_name,
      priority: 0,
      arguments: { "arguments" => [ 1 ] },
      created_at: created_at,
      updated_at: created_at
    )
    SolidQueue::ReadyExecution.where(job_id: job.id).delete_all
    SolidQueue::ScheduledExecution.where(job_id: job.id).delete_all
    job
  end

  def solid_queue_job(arguments:, created_at:, class_name: "WorkflowPhaseAdmissionJob", queue_name: "control_plane")
    SolidQueue::Job.create!(
      class_name: class_name,
      queue_name: queue_name,
      priority: 0,
      arguments: arguments,
      created_at: created_at,
      updated_at: created_at
    ).tap do |job|
      # Solid Queue can create the ready execution during enqueue.
      SolidQueue::ReadyExecution.find_or_initialize_by(job_id: job.id).update!(
        queue_name: queue_name,
        priority: 0,
        created_at: created_at
      )
    end
  end
end
