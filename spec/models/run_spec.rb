require "rails_helper"

RSpec.describe Run, :ci_only do
  include ActiveJob::TestHelper

  let(:job) { Factories.job }

  describe "agent diff storage" do
    it "uses MEDIUMTEXT-sized storage for captured diffs" do
      expect(RunDiff.columns_hash.fetch("agent_diff").limit).to eq(16.megabytes - 1)
    end

    it "persists diffs larger than MySQL TEXT" do
      large_diff = +"diff --git a/big.txt b/big.txt\n"
      large_diff << "+#{'x' * 70.kilobytes}\n"

      run = job.initial_run
      run.update!(agent_diff: large_diff)

      expect(run.reload.agent_diff.bytesize).to eq(large_diff.bytesize)
    end
  end

  describe "iteration column" do
    it "defaults iteration to 1" do
      expect(job.initial_run.iteration).to eq(1)
    end

    it "mirrors the step iteration when the dispatcher creates a run" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, iteration: 3)

      run = StepDispatcher.create_run_and_enqueue(step, workflow)

      expect(run.iteration).to eq(3)
    end
  end

  describe "agent attribution" do
    it "creates an Agent row when the Run is created" do
      run = job.initial_run

      expect(run.agent).to be_present
      expect(run.agent.resumable).to eq(run)
    end
  end

  def live_worker_queue!(queue_name, hostname: "syrus-worker-1")
    ensure_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: hostname, kind: "worker", last_heartbeat_at: Time.current,
      metadata: { "queues" => [ queue_name, "runs" ] },
      name: "#{hostname}:1", pid: 123, created_at: Time.current
    )
  end

  describe "#resume_worker_queue" do
    it "uses the workflow storage queue for mutable workflow runs" do
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        worker_storage_key: "storage-alpha"
      )
      step = Step.create!(
        workflow: workflow,
        kind: "implement",
        position: 0,
        placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
      )
      run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
      queue = Workflow.resume_queue_name("storage-alpha")

      live_worker_queue!(queue)

      expect(run.resume_worker_queue).to eq(queue)
    end

    it "does not use a hostname queue without a live non-draining consumer" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial", worker_hostname: "worker-old")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0,
        placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE)
      run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
      live_worker_queue!(Workflow.resume_queue_name("worker-other"))

      expect(run.resume_worker_queue).to be_nil
    end

    it "does not pin immutable distributed grader runs to the workflow storage queue" do
      Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
        feature.category = "Operations"
        feature.name = "Distributed workflow DAG"
      end.update!(enabled: true)
      job.repository.update!(distributed_workflow_dag_enabled: true)
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "merge_train",
        worker_storage_key: "storage-alpha"
      )
      step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 0,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
      )
      run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)

      live_worker_queue!(Workflow.resume_queue_name("storage-alpha"))
      expect(run.resume_worker_queue).to be_nil
    end
  end

  describe "AASM state machine (was Job's)" do
    it "starts queued" do
      expect(job.initial_run).to be_queued
    end

    it "queued → running via start, sets started_at" do
      run = job.initial_run
      freeze_time do
        run.start!
        expect(run.state).to eq("running")
        expect(run.started_at).to eq(Time.current)
      end
    end

    it "stamps the app revision that started it, once" do
      run = job.initial_run
      allow(SyrusVersion).to receive(:current).and_return("abc123")
      run.start!
      expect(run.reload.app_revision).to eq("abc123")
    end

    # NY37: an UPDATE holds its row lock to commit, and the lock order puts Run
    # before Job. start locked the Job and then wrote the Run; it now locks
    # the Run first, without reloading unsaved attributes.
    it "locks the Run before the Job it writes" do
      run = job.initial_run
      run.parent_session_id = "session-unsaved"
      checker = Syrus::LockOrder::Checker
      previous_mode = checker.mode
      previous_writes = ENV["SYRUS_LOCK_ORDER_WRITES"]
      checker.mode = :record
      ENV["SYRUS_LOCK_ORDER_WRITES"] = "1"
      before = checker.violations.size

      Run.transaction { run.start! }

      expect(checker.violations.drop(before).select { |v| v.held == "Job" && v.taking == "Run" }).to be_empty
      expect(run.reload).to have_attributes(state: "running", parent_session_id: "session-unsaved")
    ensure
      checker.violations.slice!(before..) if before
      checker.mode = previous_mode
      ENV["SYRUS_LOCK_ORDER_WRITES"] = previous_writes
    end

    it "running → succeeded via succeed, sets finished_at" do
      run = job.initial_run
      run.start!
      freeze_time do
        run.succeed!
        expect(run.state).to eq("succeeded")
        expect(run.finished_at).to eq(Time.current)
      end
    end

    it "queued → cancelled via cancel" do
      run = job.initial_run
      expect { run.cancel! }.to change(run, :state).from("queued").to("cancelled")
      expect(run.finished_at).to be_present
    end

    it "queued → skipped via skip" do
      run = job.initial_run
      expect { run.skip! }.to change(run, :state).from("queued").to("skipped")
      expect(run.finished_at).to be_present
    end

    it "running → failed via fail" do
      run = job.initial_run
      run.start!
      expect { run.fail! }.to change(run, :state).from("running").to("failed")
    end

    it "queued → failed via fail (pre-flight failure)" do
      run = job.initial_run
      expect { run.fail! }.to change(run, :state).from("queued").to("failed")
    end

    it "cannot succeed without starting" do
      run = job.initial_run
      expect(run.may_succeed?).to be false
    end

    it "cannot cancel a terminal run" do
      run = job.initial_run
      run.start!; run.succeed!
      expect(run.may_cancel?).to be false
    end
  end

  describe "admission capacity wakeup" do
    it "enqueues a capacity wakeup when admission sleepers exist" do
      run = job.initial_run
      sleeper = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: Factories.job_record)
      sleeper.work_unit.block!(reason: "admission_control")

      expect {
        run.wake_workflow_admission_after_completion!
      }.to have_enqueued_job(WorkflowAdmissionCapacityWakeupJob)
    end

    it "does not enqueue a capacity wakeup when no admission sleepers exist" do
      run = job.initial_run

      expect {
        run.wake_workflow_admission_after_completion!
      }.not_to have_enqueued_job(WorkflowAdmissionCapacityWakeupJob)
    end
  end

  describe "trigger_kind" do
    it "validates inclusion" do
      run = Run.new(job: job, trigger_kind: "weird")
      expect(run).not_to be_valid
    end

    it "exposes #initial?" do
      expect(job.initial_run).to be_initial
    end

    it "is not initial for other triggers" do
      followup = Run.create!(job: job, trigger_kind: "pr_comment")
      expect(followup).not_to be_initial
    end

    it "accepts 'rebase' as a valid trigger" do
      r = Run.new(job: job, trigger_kind: "rebase")
      expect(r).to be_valid
    end

    it "accepts 'auto_merge' as a valid trigger" do
      r = Run.new(job: job, trigger_kind: "auto_merge")
      expect(r).to be_valid
    end

    it "validates agent_provider" do
      r = Run.new(job: job, trigger_kind: "initial", agent_provider: "oracle")
      expect(r).not_to be_valid
      expect(r.errors[:agent_provider]).to be_present
    end

    it "exposes #rebase?" do
      r = Run.create!(job: job, trigger_kind: "rebase")
      expect(r).to be_rebase
      expect(job.initial_run).not_to be_rebase
    end
  end

  describe "execution ownership" do
    it "defaults the execution owner from the job" do
      run = Run.create!(job: job, trigger_kind: "pr_comment")

      expect(run.user).to eq(job.user)
    end

    it "rejects an execution owner from another user's job" do
      other_user = Factories.user
      run = Run.new(job: job, trigger_kind: "pr_comment", user: other_user)

      expect(run).not_to be_valid
      expect(run.errors).to have_key(:user)
    end

    it "allows the effective owner to own a run execution" do
      owner = Factories.user
      job.update!(owner_user: owner)
      run = Run.new(job: job, trigger_kind: "pr_comment", user: owner)

      expect(run).to be_valid
    end

    it "rejects a step from another user's workflow" do
      other_job = Factories.job_record
      other_workflow = Workflow.create!(job: other_job, trigger_kind: "initial")
      other_step = Step.create!(workflow: other_workflow, kind: "implement", position: 0)

      run = Run.new(job: job, step: other_step, trigger_kind: "initial")

      expect(run).not_to be_valid
      expect(run.errors).to have_key(:step)
      expect(run.errors).to have_key(:user)
    end
  end

  describe "scopes" do
    it "active = queued + running" do
      a = job.initial_run
      queued = Run.create!(job: job, trigger_kind: "pr_comment")
      a.start!; a.save!
      failed = Run.create!(job: job, trigger_kind: "manual")
      failed.update_columns(state: "failed")
      expect(job.runs.active).to contain_exactly(a, queued)
    end

    it "terminal = succeeded + failed + cancelled" do
      a = job.initial_run
      a.start!; a.succeed!; a.save!
      Run.create!(job: job, trigger_kind: "pr_comment")  # queued, not terminal
      expect(job.runs.terminal).to contain_exactly(a)
    end
  end

  describe "failure propagation" do
    it "persists the failure classification before dispatching the failed step" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial")
      step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 0,
        state: "running",
        loop_id: "grade-loop",
        iteration: 1
      )
      run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running")
      RunDiagnostic.create!(
        run: run,
        error_class: "Steps::Base::StepFailed",
        error_message: "grader rspec failed (exit 1)",
        problem_code: "grader_failure"
      )

      # The step fails twice over -- its after_update_commit and the Run's own
      # cascade both call fail_from, which is idempotent. What matters is that
      # the classification is already there on every call.
      allow(StepDispatcher).to receive(:fail_from).and_call_original
      expect(StepDispatcher).to receive(:fail_from).with(step, any_args).at_least(:once) do
        expect(run.reload.run_failure_classification&.classification).to eq("grader_failure")
      end

      run.fail!
      run.save!
    end
  end

  # Materialized on purpose: fed into IN / NOT IN against `jobs`, where the
  # subquery form makes MySQL scan all of `runs`. See Run.active_job_ids.
  describe ".active_job_ids" do
    it "returns job ids that have a queued or running Run" do
      running = job.initial_run
      running.start!
      running.save!

      expect(described_class.active_job_ids).to include(job.id)
    end

    it "excludes jobs whose Runs are all terminal" do
      finished = job.initial_run
      finished.start!
      finished.succeed!
      finished.save!

      expect(described_class.active_job_ids).not_to include(job.id)
    end

    it "reports a job once even with several active Runs" do
      job.initial_run
      Run.create!(job: job, user: job.user, trigger_kind: "pr_comment")

      expect(described_class.active_job_ids.count(job.id)).to eq(1)
    end

    it "returns plain ids rather than a relation so callers cannot re-embed it as a subquery" do
      job.initial_run

      expect(described_class.active_job_ids).to all(be_an(Integer))
    end
  end

  describe "auto-enqueue RunJob on commit" do
    around do |example|
      old_in_run_job = Thread.current[:syrus_in_run_job]
      old_current_run = Thread.current[:syrus_current_run]
      Thread.current[:syrus_in_run_job] = nil
      Thread.current[:syrus_current_run] = nil
      example.run
    ensure
      Thread.current[:syrus_in_run_job] = old_in_run_job
      Thread.current[:syrus_current_run] = old_current_run
    end

    it "enqueues a RunJob with the new Run's id" do
      job  # force creation outside the expect block so its initial-Run
      # enqueue isn't counted against this assertion
      expect {
        Run.create!(job: job, trigger_kind: "pr_comment")
      }.to have_enqueued_job(RunJob).with { |id| expect(id).to be_a(Integer) }
    end

    it "does not enqueue if the Run is created in a terminal state" do
      job
      expect {
        Run.create!(job: job, trigger_kind: "manual", state: "succeeded")
      }.not_to have_enqueued_job(RunJob)
    end

    it "enqueues with the job's SolidQueue priority for a high-priority job" do
      high_job = Factories.job_with_run(priority: "high")
      expected_priority = Job::PRIORITY_TO_SQ["high"]
      Run.create!(job: high_job, trigger_kind: "pr_comment")
      run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == RunJob }
      expect(run_jobs.last[:priority]).to eq(expected_priority)
    end

    it "enqueues with medium SolidQueue priority by default" do
      job
      Run.create!(job: job, trigger_kind: "pr_comment")
      run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == RunJob }
      expect(run_jobs.last[:priority]).to eq(Job::PRIORITY_TO_SQ["medium"])
    end

    it "enqueues with the job's SolidQueue priority when the workflow priority is left at the default" do
      high_job = Factories.job_with_run(priority: "high")
      workflow = Workflows::Initial.instantiate(job: high_job)
      step = workflow.steps.first
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear

      step.runs.create!(job: high_job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
      run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == RunJob }

      expect(run_jobs.last[:priority]).to eq(Job::PRIORITY_TO_SQ["high"])
    end

    it "enqueues at the workflow's own SolidQueue priority when it overrides the job's" do
      high_job = Factories.job_with_run(priority: "high")
      workflow = Workflows::Initial.instantiate(job: high_job)
      workflow.update!(priority: "low")
      step = workflow.steps.first
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear

      step.runs.create!(job: high_job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
      run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == RunJob }

      expect(run_jobs.last[:priority]).to eq(Job::PRIORITY_TO_SQ["low"])
      expect(run_jobs.last[:priority]).not_to eq(Job::PRIORITY_TO_SQ["high"])
    end

    it "enqueues main_grader workflow runs ahead of urgent user work" do
      main_grader_job = Factories.job_record(
        user: job.user,
        repository: job.repository,
        kind: "main_grader",
        issue_title: "main_grader:abc123",
        issue_number: nil
      )
      workflow = Workflows::MainGrader.instantiate(job: main_grader_job)
      step = workflow.steps.first
      urgent_priority = Job::PRIORITY_TO_SQ["urgent"]

      ActiveJob::Base.queue_adapter.enqueued_jobs.clear

      step.runs.create!(
        job: main_grader_job,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider
      )
      run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == RunJob }

      expect(run_jobs.last[:priority]).to be < urgent_priority
    end

    it "enqueues AutoMerge workflow runs on the merges queue" do
      job
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      workflow = Workflows::AutoMerge.instantiate(job: job)
      step = workflow.steps.first

      expect {
        step.runs.create!(
          job: job,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider
        )
      }.to have_enqueued_job(RunJob).on_queue("merges")
    end

    it "enqueues Rebase workflow runs on the merges queue" do
      job
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      workflow = Workflows::Rebase.instantiate(job: job)
      step = workflow.steps.first

      expect {
        step.runs.create!(
          job: job,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider
        )
      }.to have_enqueued_job(RunJob).on_queue("merges")
    end

    it "enqueues StackRebase workflow runs on the merges queue" do
      job
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      workflow = Workflows::StackRebase.instantiate(job: job)
      step = workflow.steps.first

      expect {
        step.runs.create!(
          job: job,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider
        )
      }.to have_enqueued_job(RunJob).on_queue("merges")
    end

    it "enqueues Initial workflow runs on the runs queue" do
      job
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      workflow = Workflows::Initial.instantiate(job: job)
      step = workflow.steps.first

      expect {
        step.runs.create!(
          job: job,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider
        )
      }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    it "enqueues when a RunJob thread creates a Run for a different workflow" do
      current_run = job.initial_run
      other_job = Factories.job_with_run
      other_workflow = Workflow.create!(
        job: other_job,
        trigger_kind: "rebase",
        agent_provider: other_job.agent_provider
      )
      other_step = Step.create!(workflow: other_workflow, kind: "agent_rebase", position: 0)
      Thread.current[:syrus_in_run_job] = true
      Thread.current[:syrus_current_run] = current_run

      expect {
        other_step.runs.create!(job: other_job, trigger_kind: "rebase")
      }.to have_enqueued_job(RunJob).with { |id|
        expect(Run.find(id).workflow_id).to eq(other_workflow.id)
      }
    end

    it "does not enqueue when a RunJob thread creates another Run in the current workflow" do
      current_run = job.initial_run
      next_step = Step.create!(workflow: current_run.workflow, kind: "implement", position: 99)
      Thread.current[:syrus_in_run_job] = true
      Thread.current[:syrus_current_run] = current_run

      expect {
        next_step.runs.create!(job: job, trigger_kind: "initial")
      }.not_to have_enqueued_job(RunJob)
    end

    it "enqueues a workflow-backed Run when there is no current RunJob thread" do
      current_run = job.initial_run
      next_step = Step.create!(workflow: current_run.workflow, kind: "implement", position: 99)

      expect {
        next_step.runs.create!(job: job, trigger_kind: "initial")
      }.to have_enqueued_job(RunJob).with { |id|
        expect(Run.find(id).workflow_id).to eq(current_run.workflow_id)
      }
    end
  end

  describe "transcript retention on success" do
    it "keeps ProviderSession transcript_jsonl when the Run transitions to succeeded" do
      run = job.initial_run
      run.start!; run.save!
      session = ProviderSession.create!(resumable: run, session_id: "abc", transcript_jsonl: "big payload")
      run.succeed!; run.save!
      expect(session.reload.transcript_jsonl).to eq("big payload")
    end

    it "does not clear transcript when the Run fails" do
      run = job.initial_run
      run.start!; run.save!
      session = ProviderSession.create!(resumable: run, session_id: "abc", transcript_jsonl: "big payload")
      run.fail!; run.save!
      expect(session.reload.transcript_jsonl).to eq("big payload")
    end

    it "is a no-op when the Run has no ProviderSession" do
      run = job.initial_run
      run.start!; run.save!
      run.succeed!; run.save!
      expect(run.reload.state).to eq("succeeded")
    end
  end

  describe "resource summary refresh" do
    it "refreshes the durable resource summary when the Run completes" do
      run = job.initial_run
      run.start!
      run.save!

      run.succeed!
      run.save!

      expect(RunResourceSummary.find_by!(run: run)).to have_attributes(job: job, step: run.step, workflow: run.workflow, finished_at: run.reload.finished_at)
    end
  end

  describe "failure dispatch" do
    it "propagates an unretried Run failure to the Step and Workflow" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")

      run.fail!
      run.save!

      expect(step.reload).to be_failed
      expect(workflow.reload).to be_failed
    end
  end

  describe "cancellation dispatch" do
    it "does not cancel a workflow when an obsolete Run is cancelled on an already-terminal Step" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "running")
      step = Step.create!(workflow: workflow, kind: "agent_rebase", position: 0, state: "succeeded")
      run = step.runs.create!(job: job, trigger_kind: "rebase", state: "queued")

      run.cancel!
      run.save!

      expect(step.reload).to be_succeeded
      expect(workflow.reload).to be_running
    end

    it "requests termination for live spawned processes owned by the cancelled Run" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "running")
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      process = SpawnedProcess.create!(
        run: run,
        workflow: workflow,
        kind: "grader",
        command: "bin/rspec-ci",
        hostname: "worker-1",
        started_at: 1.minute.ago
      )

      run.cancel!
      run.save!

      expect(process.reload.kill_requested_at).to be_present
      expect(process.kill_requested_by_user).to be_nil
    end

    it "does not cancel a workflow when a Run is skipped" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "running")
      step = Step.create!(workflow: workflow, kind: "agent_rebase", position: 0, state: "queued")
      run = step.runs.create!(job: job, trigger_kind: "rebase", state: "queued")

      run.skip!
      run.save!

      expect(step.reload).to be_queued
      expect(workflow.reload).to be_running
    end
  end

  describe "worker_died step retry scheduling" do
    let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
    let(:step) { Step.create!(workflow: workflow, kind: "grader", position: 0, state: "running") }

    def make_worker_died_run!(step)
      r = step.runs.create!(job: job, trigger_kind: "initial", state: "failed",
                             agent_outcome: "worker_died", finished_at: Time.current)
      r.create_run_failure_classification!(
        classification: "worker_died",
        retryable: true,
        classified_at: Time.current
      )
      r
    end

    def make_git_transport_run!(step, state: "failed")
      r = step.runs.create!(job: job, trigger_kind: "initial", state: state, finished_at: state == "failed" ? Time.current : nil)
      r.create_run_diagnostic!(
        error_class: "WorkflowSourceSnapshots::InfrastructureStateError",
        error_message: "immutable source checkout failed: Failed to connect to github.com port 443",
        problem_code: "git_transport_transient"
      )
      r
    end

    it "schedules a bounded delayed in-place retry for a transient immutable checkout failure" do
      now = Time.zone.parse("2026-11-18 12:00:00 UTC")
      travel_to(now) do
        run = make_git_transport_run!(step, state: "running")

        expect {
          run.fail!
          run.save!
        }.to have_enqueued_job(AutoRetryJob).exactly(:once)

        expect(step.reload).to be_running
        attempt = AutoRetryAttempt.find_by!(run: run)
        expect(attempt).to have_attributes(
          failure_classification: "git_transport_transient",
          retry_kind: "failed_step",
          attempt_number: 1
        )
        expect(attempt.scheduled_at).to eq(now + AutoRetryAttempt::BACKOFFS.first + (run.id % 61).seconds)
      end
    end

    # Pins formal/SyrusModel/RetryBudget.lean `in_place_per_step` (NY11): the
    # in-place budget is per Step, so a sibling Step still retries in place
    # after another Step used the whole job-wide count for the classification.
    it "gives each Step its own in-place budget for transient Git transport failures" do
      AutoRetryAttempt::MAX_ATTEMPTS.times do
        spent = make_git_transport_run!(step)
        AutoRetryAttempt.create!(job: job, workflow: workflow, run: spent, agent_provider: spent.agent_provider.presence || job.agent_provider,
                                 failure_classification: "git_transport_transient", retry_kind: "failed_step",
                                 attempt_number: 1, scheduled_at: Time.current, performed_at: Time.current)
      end
      sibling = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "running")
      run = make_git_transport_run!(sibling, state: "running")

      run.fail!
      run.save!

      expect(AutoRetryAttempt.charged_for(job: job, agent_provider: run.agent_provider.presence || job.agent_provider,
                                               failure_classification: "git_transport_transient").count)
        .to eq(AutoRetryAttempt::MAX_ATTEMPTS + 1)
      expect(sibling.reload).to be_running
    end

    it "fails normally after transient Git transport in-place retries are exhausted" do
      AutoRetryAttempt::MAX_ATTEMPTS.times { make_git_transport_run!(step) }
      run = make_git_transport_run!(step, state: "running")

      run.fail!
      run.save!

      expect(step.reload).to be_failed
      expect(AutoRetryAttempt.where(run: run)).to be_empty
    end

    it "does not replay an agentic step for a transient Git transport failure" do
      agentic_step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "running")
      run = make_git_transport_run!(agentic_step, state: "running")

      run.fail!
      run.save!

      expect(run.reload).to be_failed
      expect(AutoRetryAttempt.where(run: run)).to be_empty
    end

    it "does not schedule an AutoRetryAttempt for non-idempotent in-place fanout replay" do
      fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 1, state: "running")
      run = make_git_transport_run!(fanout, state: "running")

      run.fail!
      run.save!

      expect(AutoRetryAttempt.where(run: run)).to be_empty
    end

    it "schedules an auto-retry and keeps the step running on the first worker_died" do
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")

      run.agent_outcome = "worker_died"
      expect {
        run.fail!
        run.save!
      }.to have_enqueued_job(AutoRetryJob)

      expect(step.reload).not_to be_failed
      attempt = AutoRetryAttempt.find_by!(run: run)
      expect(attempt).to have_attributes(
        failure_classification: "worker_died",
        retry_kind: "failed_step",
        attempt_number: 1
      )
      expect(step.runs.where(state: "queued").count).to eq(0)
    end

    it "keeps scheduling retries until the budget is exhausted" do
      make_worker_died_run!(step)
      make_worker_died_run!(step)

      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      run.agent_outcome = "worker_died"
      run.fail!
      run.save!

      expect(step.reload).not_to be_failed
      expect(AutoRetryAttempt.find_by!(run: run)).to have_attributes(attempt_number: 3)
      expect(step.runs.where(state: "queued").count).to eq(0)
    end

    it "fails the step normally once WORKER_DIED_STEP_MAX_RETRIES prior worker_died runs exist" do
      Run::WORKER_DIED_STEP_MAX_RETRIES.times { make_worker_died_run!(step) }

      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      run.agent_outcome = "worker_died"
      run.fail!
      run.save!

      expect(step.reload).to be_failed
      expect(step.runs.where(state: "queued").count).to eq(0)
      expect(AutoRetryAttempt.where(run: run)).to be_empty
    end

    it "jitters simultaneous worker_died grader retries" do
      first = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      second_step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "running")
      second = second_step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      first.update!(agent_outcome: "worker_died")
      first.fail!
      first.save!
      second.update!(agent_outcome: "worker_died")
      second.fail!
      second.save!

      scheduled_times = AutoRetryAttempt.where(run: [ first, second ]).order(:id).pluck(:scheduled_at)
      expect(scheduled_times.first.to_i).not_to eq(scheduled_times.second.to_i)
    end

    it "does not spend one grader step's worker_died retry budget on sibling graders" do
      steps = [
        step,
        Step.create!(workflow: workflow, kind: "grader", position: 1, state: "running"),
        Step.create!(workflow: workflow, kind: "grader", position: 2, state: "running"),
        Step.create!(workflow: workflow, kind: "grader", position: 3, state: "running")
      ]
      runs = steps.map { |grader_step| grader_step.runs.create!(job: job, trigger_kind: "initial", state: "running") }

      runs.each do |grader_run|
        grader_run.update!(agent_outcome: "worker_died")
        grader_run.fail!
        grader_run.save!
      end

      expect(AutoRetryAttempt.where(run: runs).pluck(:attempt_number)).to eq([ 1, 1, 1, 1 ])
      expect(steps.map { |grader_step| grader_step.reload.state }).to all(eq("running"))
    end

    it "skips the in-place retry for non-worker_died failures and fails the step immediately" do
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      run.agent_outcome = "agent_max_turns"
      run.fail!
      run.save!

      expect(step.reload).to be_failed
      expect(step.runs.where(state: "queued").count).to eq(0)
    end

    # A worker disappearing mid-fanout used to hard-fail the Workflow and take
    # whole merge trains with it, so
    # StepDispatcher#retry_step_after_infrastructure_failure! now reopens the
    # Step and gives it a fresh Run. Re-running the fanout is safe: it reuses an
    # already-materialized grader chain rather than inserting a second one
    # (Steps::GraderFanout), and the retry is bounded by
    # INFRASTRUCTURE_STEP_RETRY_LIMIT. The AutoRetryAttempt path stays declined
    # for this kind, which is what NON_IDEMPOTENT_IN_PLACE_RETRY_STEP_KINDS is
    # for -- the two mechanisms are separate.
    it "retries a worker-died fanout step in place rather than failing the workflow" do
      fanout_step = Step.create!(workflow: workflow, kind: "grader_fanout", position: 1, state: "running")
      run = fanout_step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      run.agent_outcome = "worker_died"

      run.fail!
      run.save!

      expect(run.reload).to be_failed
      expect(fanout_step.reload).to be_queued
      expect(fanout_step.runs.where(state: "queued").count).to eq(1)
      expect(workflow.reload).not_to be_failed
      expect(AutoRetryAttempt.count).to eq(0)
    end

    it "does not retry failed grader commands just because process cleanup looks stopped" do
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      run.create_run_diagnostic!(
        error_class: "Steps::Base::StepFailed",
        error_message: "grader react-tests failed (exit 1)",
        problem_code: "grader_failure"
      )
      SpawnedProcess.create!(
        run: run,
        workflow: workflow,
        kind: "grader",
        command: "npm run test:react",
        hostname: "worker-1",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago,
        outcome: "stopped"
      )

      run.fail!
      run.save!

      expect(step.reload).to be_failed
      expect(step.runs.where(state: "queued").count).to eq(0)
      expect(run.reload.run_failure_classification.classification).to eq("grader_failure")
    end

    it "keeps the step and workflow open when a retry is scheduled" do
      run = step.runs.create!(job: job, trigger_kind: "initial", state: "running")
      run.agent_outcome = "worker_died"

      run.fail!
      run.save!

      expect(step.reload).to be_running
      expect(step.workflow.reload).not_to be_failed
      expect(AutoRetryAttempt.exists?(run: run)).to be(true)
    end
  end

  describe "#terminal?" do
    it "is false for queued and running" do
      run = job.initial_run
      expect(run).not_to be_terminal
      run.start!
      expect(run).not_to be_terminal
    end

    it "is true for succeeded, failed, cancelled, and skipped" do
      [ ->(r) { r.start!; r.succeed! }, ->(r) { r.fail! }, ->(r) { r.cancel! }, ->(r) { r.skip! } ].each do |drive|
        run = Run.create!(job: Factories.job_with_run, trigger_kind: "pr_comment")
        drive.call(run)
        expect(run).to be_terminal
      end
    end
  end

  describe "resume-worker queue routing (#enqueue_run_job)" do
    include ActiveJob::TestHelper

    let(:run) { job.initial_run }
    let(:workflow) { run.workflow }

    def fresh_worker!(hostname)
      InstanceVersion.create!(hostname: hostname, role: "worker", version: "test-sha",
                              started_at: Time.current, last_heartbeat_at: Time.current)
    end

    def live_capable_worker_queue!(queue_name, capabilities:, hostname: "syrus-worker-1", capability_diagnostics: {})
      ensure_solid_queue_test_tables!
      SolidQueue::Process.create!(
        hostname: hostname,
        kind: "worker",
        last_heartbeat_at: Time.current,
        metadata: { "queues" => [ queue_name ], "capabilities" => capabilities, "capability_diagnostics" => capability_diagnostics },
        name: "#{hostname}:1",
        pid: 123,
        created_at: Time.current
      )
    end

    it "uses the normal :runs queue when no worker hostname is recorded" do
      run  # force Job/Run creation before clearing so factory noise is excluded
      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    it "forces reenqueue even when the inline workflow driver is active" do
      run  # force Job/Run creation before clearing so factory noise is excluded
      clear_enqueued_jobs
      Thread.current[:syrus_current_run] = run

      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "routes to the pod's resume queue when the recorded worker is live" do
      workflow.update_column(:worker_hostname, "syrus-worker-1")
      fresh_worker!("syrus-worker-1")
      live_worker_queue!("resume-syrus-worker-1")

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("resume-syrus-worker-1")
    end

    it "routes to the storage-affinity resume queue when it has a live worker" do
      workflow.update_column(:worker_storage_key, "storage-a")
      live_worker_queue!("resume-storage-a")

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("resume-storage-a")
    end

    it "falls back to :runs when the recorded worker is gone (no fresh instance)" do
      workflow.update_column(:worker_hostname, "syrus-worker-dead")

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    it "does not treat an incompatible live resume queue as compatible for default Linux work" do
      workflow.update!(worker_storage_key: "storage-mac")
      live_capable_worker_queue!(
        "resume-storage-mac",
        capabilities: { "os" => [ "macos" ] }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    it "keeps default Linux requirements on the broad runs queue" do
      run

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    it "keeps planner-recorded default Linux requirements on the broad runs queue" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "linux" ] },
        planned_execution_source: "prompt"
      )
      run
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
      expect(workflow.reload.artifact("run_queue_decisions").last).to include(
        "queue_name" => "runs",
        "requirements" => { "os" => [ "linux" ] },
        "blocked" => false
      )
    end

    it "routes macOS implementation work to a capable compute queue" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ] }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs-macos-arm64")
      expect(workflow.reload.artifact("run_queue_decisions").last).to include(
        "queue_name" => "runs-macos-arm64",
        "requirements" => { "os" => [ "macos" ] },
        "blocked" => false
      )
    end

    it "routes macOS work using fresh worker health sample capabilities when process metadata has none" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "operator"
      )
      live_worker_queue!("runs-macos-arm64", hostname: "mac-mini-a")
      WorkerHostHealthSample.create!(
        hostname: "mac-mini-a",
        worker_storage_key: "storage-mac",
        role: "worker",
        version: "abc123",
        observed_at: Time.current,
        cpu_used_percent: 20,
        capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] },
        capability_diagnostics: { "xcode" => true }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs-macos-arm64")
      expect(workflow.reload.artifact("run_queue_decisions").last).to include(
        "queue_name" => "runs-macos-arm64",
        "requirements" => { "os" => [ "macos" ] },
        "blocked" => false,
        "live_workers" => contain_exactly(
          include(
            "hostname" => "mac-mini-a",
            "selected_queue" => true,
            "worker_storage_key" => "storage-mac"
          )
        )
      )
      expect(workflow.artifact("run_queue_decisions").last.dig("live_workers", 0)).not_to include(
        "capabilities", "capability_diagnostics"
      )
    end

    it "routes by OS without treating toolchain diagnostics as admission requirements" do
      requirements = { "os" => [ "macos" ] }
      workflow.update!(
        planned_execution_capabilities: requirements,
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ], "toolchain" => [ "xcode" ] },
        capability_diagnostics: {
          "xcode" => true,
          "ios_simulator" => false,
          "xcode_version" => "16.4",
          "developer_dir" => "/Applications/Xcode.app/Contents/Developer",
          "ios_simulator_runtimes" => []
        }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs-macos-arm64")
      expect(workflow.reload.artifact("run_queue_decisions").last).to include(
        "queue_name" => "runs-macos-arm64",
        "requirements" => requirements,
        "blocked" => false,
        "live_workers" => contain_exactly(
          include(
            "hostname" => "syrus-worker-1",
            "selected_queue" => true
          )
        )
      )
    end

    it "rejects dependency metadata as worker admission capabilities" do
      requirements = {
        "os" => [ "macos" ],
        "arch" => [ "arm64" ],
        "toolchain" => [ "xcode" ],
        "runtime" => [ "ios_simulator" ]
      }
      expect {
        workflow.update!(
          planned_execution_capabilities: requirements,
          planned_execution_source: "explicit"
        )
      }.to raise_error(ActiveRecord::RecordInvalid) { |error|
        expect(error.record.errors).to have_key(:planned_execution_capabilities)
      }
    end

    it "does not route new macOS work to a draining worker" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ] }
      )
      MacosWorkerDrain.create!(
        hostname: "syrus-worker-1",
        state: "draining",
        drain_started_at: Time.current,
        desired_git_sha: "newsha"
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.not_to have_enqueued_job(RunJob)
      expect(run.reload).not_to be_failed
      expect(workflow.reload.artifact("run_queue_blocked")).to include(
        "queue_name" => "runs-macos-arm64",
        "reason" => "no_live_worker_for_capabilities"
      )
    end

    it "rejects unsupported Windows implementation requirements before queue resolution" do
      expect {
        workflow.update!(
          planned_execution_capabilities: { "os" => [ "windows" ] },
          planned_execution_source: "explicit"
        )
      }.to raise_error(ActiveRecord::RecordInvalid) { |error|
        expect(error.record.errors).to have_key(:planned_execution_capabilities)
      }
    end

    it "keeps explicit Linux feature work on runs when a broad worker advertises the feature" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "linux" ] },
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "runs",
        capabilities: { "os" => [ "linux" ] }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    it "preserves compatible sticky resume routing for capability-specific mutable work" do
      workflow.update!(
        worker_storage_key: "storage-mac",
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "resume-storage-mac",
        capabilities: { "os" => [ "macos" ] }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("resume-storage-mac")
    end

    it "falls through to a capability queue when a sticky resume worker is incompatible" do
      workflow.update!(
        worker_storage_key: "storage-linux",
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "resume-storage-linux",
        capabilities: { "os" => [ "linux" ] }
      )
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ] },
        hostname: "syrus-worker-2"
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs-macos-arm64")
    end

    it "routes immutable distributed grader runs by target capabilities instead of sticky workflow storage" do
      Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
        feature.category = "Operations"
        feature.name = "Distributed workflow DAG"
      end.update!(enabled: true)
      Feature.clear_enabled_cache!
      job.repository.update!(distributed_workflow_dag_enabled: true)
      workflow.update!(worker_storage_key: "storage-linux")
      grader_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 99,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: { "capabilities" => { "os" => [ "macos" ] } }
      )
      live_capable_worker_queue!(
        "resume-storage-linux",
        capabilities: { "os" => [ "linux" ] }
      )
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ] },
        hostname: "syrus-worker-2"
      )
      grader_run = grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)

      clear_enqueued_jobs
      expect { grader_run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs-macos-arm64")
    end

    it "routes immutable distributed backend graders to any Linux worker when the parent workflow is macOS-planned" do
      Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
        feature.category = "Operations"
        feature.name = "Distributed workflow DAG"
      end.update!(enabled: true)
      Feature.clear_enabled_cache!
      job.repository.update!(distributed_workflow_dag_enabled: true)
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "inferred",
        worker_storage_key: "storage-mac"
      )
      backend_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 99,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: { "name" => "backend-tests", "required_capabilities" => { "os" => [ "linux" ] } }
      )
      live_capable_worker_queue!(
        "resume-storage-mac",
        capabilities: { "os" => [ "macos" ] }
      )
      live_capable_worker_queue!(
        "runs",
        capabilities: { "os" => [ "linux" ] },
        hostname: "syrus-worker-linux"
      )
      backend_run = backend_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)

      clear_enqueued_jobs
      expect { backend_run.reenqueue! }.to have_enqueued_job(RunJob).on_queue("runs")
    end

    # These used to assert the Run was FAILED. The visibility they were
    # protecting is still asserted -- the artifact, the block reason, the
    # refusal to enqueue onto a queue nobody consumes -- but the Run now waits
    # instead of dying. Failing it made `no_capable_worker` reach
    # MergeTrainFailureHandler as a member-attributed grader failure and tear
    # down whole merge-train assemblies for a capability gap.
    it "blocks visibly instead of enqueueing to an unconsumed capability queue" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.not_to have_enqueued_job(RunJob)
      expect(run.reload).not_to be_failed
      expect(workflow.reload.artifact("run_queue_blocked")).to include(
        "queue_name" => "runs-macos-arm64",
        "reason" => "no_live_worker_for_capabilities"
      )
      expect(workflow.reload.artifact("start_blocked_reason")).to eq(RunQueueResolver::BLOCKED_OUTCOME)
    end

    it "blocks visibly when macOS requirements have no capable worker" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )
      live_capable_worker_queue!(
        "runs",
        capabilities: { "os" => [ "linux" ] }
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.not_to have_enqueued_job(RunJob)
      expect(run.reload).not_to be_failed
      expect(workflow.reload.artifact("run_queue_blocked")).to include(
        "queue_name" => "runs-macos-arm64",
        "requirements" => { "os" => [ "macos" ] },
        "reason" => "no_live_worker_for_capabilities"
      )
    end

    # Regression: a merge train's grader handed back during a brief worker
    # outage blocked the train's WorkUnit in place, which surrendered the
    # repository landing slot while the train stayed in flight. A later train
    # took the slot, and the parked train -- fully graded -- waited behind it.
    # A landing that cannot place a step fails and is held instead (the
    # landing-slot decision), keeping its members' approval.
    it "fails and holds a landing workflow instead of parking it with the landing slot released" do
      landing = Workflow.create!(job: job, trigger_kind: "merge_train",
                                 planned_execution_capabilities: { "os" => [ "macos" ] },
                                 planned_execution_source: "explicit")
      landing_step = Step.create!(workflow: landing, kind: "merge_train_assemble", position: 0)
      landing_run = landing_step.runs.create!(job: job, trigger_kind: landing.trigger_kind, agent_provider: landing.agent_provider)

      clear_enqueued_jobs
      expect { landing_run.reenqueue! }.not_to have_enqueued_job(RunJob)

      expect(landing.reload).to be_failed
      expect(landing.artifact(Workflows::AutoMerge::LANDING_FAILURE_CODE_ARTIFACT)).to eq(LandingFailureCode::NO_CAPABLE_WORKER)
      expect(landing.artifact(LandingCapabilityHold::ARTIFACT)).to include("requirements" => { "os" => [ "macos" ] },
                                                                           "step_id" => landing_step.id)
      expect(landing.failure_reason).to start_with("no_capable_worker: no live worker can run merge_train_assemble")
      expect(landing.work_unit&.blocked_reason).not_to eq(RunQueueResolver::BLOCKED_OUTCOME)
    end

    # Blocking is only better than failing if it can end. The recheck is what
    # makes a capability gap recover on its own the moment a capable worker
    # joins, instead of parking the step forever.
    it "schedules a re-check so the step starts when a capable worker appears" do
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )

      clear_enqueued_jobs
      expect { run.reenqueue! }.to have_enqueued_job(WorkflowPhaseAdmissionJob)
    end
  end

  describe "Workflow#record_worker_hostname!" do
    it "stamps the current worker hostname and storage key" do
      workflow = job.initial_run.workflow
      allow(SyrusVersion).to receive(:hostname).and_return("syrus-worker-7")
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-7")

      workflow.record_worker_hostname!
      expect(workflow.reload.worker_hostname).to eq("syrus-worker-7")
      expect(workflow.worker_storage_key).to eq("storage-7")

      # Idempotent: no redundant write when already stamped for this host.
      writes = []
      capture = ->(event) { writes << event.payload[:sql] if event.payload[:sql].match?(/UPDATE .*workflows/i) }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { workflow.record_worker_hostname! }
      expect(writes).to be_empty
    end
  end
end
