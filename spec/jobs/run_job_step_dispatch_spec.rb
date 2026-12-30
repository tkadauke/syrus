require "rails_helper"

# RunJob's step-dispatch path. Stubs the handler so we don't shell
# out to claude / git in these tests — the handler invocations
# themselves are exercised by the dedicated handler specs (and
# end-to-end via the existing run_job_spec for the legacy path).
RSpec.describe RunJob, "step-dispatch path", :ci_only do
  let(:job)      { Factories.job(issue_number: 42) }
  let!(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let!(:s_implement) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:s_summarize) { Step.create!(workflow: workflow, kind: "summarize", position: 1) }
  let!(:s_pr_open)   { Step.create!(workflow: workflow, kind: "pr_open",   position: 2) }

  before do
    s_implement.update!(next_step_id: s_summarize.id)
    s_summarize.update!(next_step_id: s_pr_open.id)
  end

  # Replace each handler with a stub that just succeeds. Specific
  # handlers are tested in their own files.
  let(:noop_handler_class) do
    Class.new(Steps::Base) do
      def call; nil; end
    end
  end

  before do
    allow(Steps).to receive(:handler_for).and_return(noop_handler_class)
    allow(RunHostAdmission).to receive(:call) do |run:, **|
      RunHostAdmission::Decision.new(
        action: "admit",
        reason: "test_dispatch_path",
        delay: nil,
        details: { "run_id" => run.id }
      )
    end
  end

  it "drives the first step's Run through Steps.handler_for and succeeds" do
    run = StepDispatcher.start_workflow(workflow)
    expect(run.step).to eq(s_implement)
    expect(run.state).to eq("queued")

    described_class.perform_now(run.id)

    run.reload
    s_implement.reload
    expect(run.state).to eq("succeeded")
    expect(s_implement.state).to eq("succeeded")
  end

  it "clears stale worker_died outcome when the run later completes successfully" do
    run = StepDispatcher.start_workflow(workflow)
    run.update!(agent_outcome: "worker_died")

    described_class.perform_now(run.id)

    expect(run.reload).to be_succeeded
    expect(run.agent_outcome).to be_nil
  end

  it "retries transient lifecycle lock conflicts without rerunning the handler" do
    handler_calls = 0
    lock_raised = false
    counting_handler = Class.new(Steps::Base) do
      define_method(:call) { handler_calls += 1 }
    end
    allow(Steps).to receive(:handler_for).and_return(counting_handler)
    allow_any_instance_of(described_class).to receive(:succeed_run!).and_wrap_original do |original, *args|
      unless lock_raised
        lock_raised = true
        raise ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded"
      end

      original.call(*args)
    end

    run = StepDispatcher.start_workflow(workflow)
    allow_any_instance_of(described_class).to receive(:next_inline_run).and_return(nil)

    described_class.perform_now(run.id)

    expect(handler_calls).to eq(1)
    expect(run.reload).to be_succeeded
    expect(s_implement.reload).to be_succeeded
  end

  it "retries transient failure-accounting lock conflicts without rerunning the handler" do
    handler_calls = 0
    lock_conflict_raised = false
    failing_handler = Class.new(Steps::Base) do
      define_method(:call) do
        handler_calls += 1
        raise "handler failed"
      end
    end
    allow(Steps).to receive(:handler_for).and_return(failing_handler)
    allow(workflow).to receive(:record_run_failure!).and_wrap_original do |original|
      unless lock_conflict_raised
        lock_conflict_raised = true
        raise ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded"
      end

      original.call
    end

    run = StepDispatcher.start_workflow(workflow)

    expect {
      described_class.perform_now(run.id)
    }.to raise_error(RuntimeError, "handler failed")

    expect(handler_calls).to eq(1)
    expect(run.reload).to be_failed
    expect(workflow.reload.failure_count).to eq(1)
  end

  it "marks a cannot-proceed report blocked without failing or enqueueing a retry" do
    blocking_handler = Class.new(Steps::Base) do
      def call
        workflow.set_artifact!("cannot_proceed", {
          "reason" => "mull-runner is not installed on the worker",
          "run_id" => run.id,
          "step_id" => step.id
        })
        raise Steps::Base::CannotProceed, "mull-runner is not installed on the worker"
      end
    end
    allow(Steps).to receive(:handler_for).and_return(blocking_handler)
    run = StepDispatcher.start_workflow(workflow)

    expect {
      described_class.perform_now(run.id)
    }.not_to have_enqueued_job(RunJob)

    expect(run.reload).to be_blocked
    expect(s_implement.reload).to be_blocked
    expect(workflow.reload).to be_blocked
    expect(workflow.failure_count).to eq(0)
    expect(workflow.auto_retry_attempts).to be_empty
    expect(job.reload).to be_running
    expect(job.needs_attention_reason).to eq("agent_cannot_proceed")
    expect(s_summarize.reload).to be_cancelled
  end

  it "fails a transient cannot-proceed report through the normal retryable failure path" do
    transient_handler = Class.new(Steps::Base) do
      def call
        workflow.set_artifact!("cannot_proceed", {
          "reason" => "dependency preparation hit a read timeout",
          "details" => "proxy connection reset",
          "run_id" => run.id,
          "step_id" => step.id,
          "disposition" => "failed",
          "failure_classification" => "timeout",
          "retryable" => true
        })
        raise Steps::Base::CannotProceed, "dependency preparation hit a read timeout"
      end
    end
    allow(Steps).to receive(:handler_for).and_return(transient_handler)
    run = StepDispatcher.start_workflow(workflow)

    described_class.perform_now(run.id)

    expect(run.reload).to be_failed
    expect(run.run_failure_classification).to have_attributes(classification: "timeout", retryable: true)
    expect(s_implement.reload).to be_queued
    expect(s_implement.runs.count).to eq(2)
    expect(s_implement.latest_run).to be_queued
    expect(workflow.reload).to be_running
    expect(job.reload).to be_running
    expect(job.needs_attention_reason).not_to eq("agent_cannot_proceed")
  end

  it "keeps a post-implementation review CannotProceed advisory" do
    review_step = Step.create!(workflow: workflow, kind: "post_implementation_review", position: 3)
    s_pr_open.update!(next_step: review_step)
    advisory_handler = Class.new(Steps::Base) do
      def call
        raise Steps::Base::CannotProceed, "submit_review_notes is unavailable" if step.kind == "post_implementation_review"
      end
    end
    allow(Steps).to receive(:handler_for).and_return(advisory_handler)
    run = StepDispatcher.start_workflow(workflow)

    described_class.perform_now(run.id)

    expect(review_step.reload).to be_skipped
    expect(review_step.runs.last).to be_skipped
    expect(workflow.reload).to be_succeeded
    expect(job.reload).to be_implemented
    expect(job).not_to be_needs_attention
    expect(WorkflowWarning.where(step: review_step).last).to have_attributes(kind: PostImplementationReviewFailure::KIND, state: "pending")
  end

  it "keeps an ordinary post-implementation review exception advisory" do
    review_step = Step.create!(workflow: workflow, kind: "post_implementation_review", position: 3)
    s_pr_open.update!(next_step: review_step)
    advisory_handler = Class.new(Steps::Base) do
      def call
        raise "review crashed" if step.kind == "post_implementation_review"
      end
    end
    allow(Steps).to receive(:handler_for).and_return(advisory_handler)
    run = StepDispatcher.start_workflow(workflow)

    expect { described_class.perform_now(run.id) }.not_to raise_error

    expect(review_step.reload).to be_skipped
    expect(workflow.reload).to be_succeeded
    expect(WorkflowWarning.where(step: review_step).last.evidence).to include("reason" => "review crashed")
  end

  it "marks a step-skipped handler outcome skipped and advances the workflow" do
    skipped_handler = Class.new(Steps::Base) do
      def call
        raise Steps::Base::StepSkipped.new("preview preparation unavailable: seed failed", reason: "preview_seed_failed")
      end
    end
    allow(Steps).to receive(:handler_for).and_return(skipped_handler)
    run = StepDispatcher.start_workflow(workflow)

    described_class.perform_now(run.id)

    expect(run.reload).to be_skipped
    expect(s_implement.reload).to be_skipped
    expect(s_implement.details).to include("skipped" => true, "skip_reason" => "preview_seed_failed")
    expect(s_summarize.reload.runs.count).to eq(1)
  end

  it "localizes the Run start event while retaining the machine-readable transition" do
    run = StepDispatcher.start_workflow(workflow)
    I18n.with_locale(:de) do
      WorkflowActivity.synchronously { described_class.perform_now(run.id) }
    end

    event = WorkflowActivityEvent.find_by!(event_type: "run_started", run_id: run.id)
    expect(event.message).to eq(I18n.t!("services.workflow_activity.run_started", locale: :de, id: run.id))
    expect(event.metadata).to include("from_state" => "queued", "to_state" => "running")
  end

  it "captures and clears the Solid Queue role on workflow activity events" do
    run = StepDispatcher.start_workflow(workflow)

    WorkflowActivity.synchronously do
      described_class.perform_now(run.id)
    end

    started_event = WorkflowActivityEvent.find_by!(event_type: "run_started", run_id: run.id)
    expect(started_event.queue_role).to eq("runs")
    expect(Thread.current[:syrus_current_queue_role]).to be_nil
  end

  it "transitions Workflow to running and drives the chain through to succeeded in one perform" do
    # With inline-chain dispatch, RunJob.perform doesn't bounce
    # back through SQ between steps — it loops over the chain in
    # one worker invocation. So the Workflow goes queued →
    # running → succeeded inside the same perform_now call when
    # every handler returns cleanly.
    run = StepDispatcher.start_workflow(workflow)
    expect(workflow.reload.state).to eq("queued")
    described_class.perform_now(run.id)
    expect(workflow.reload.state).to eq("succeeded")
  end

  it "advances through every Step in the chain in a single perform invocation" do
    StepDispatcher.start_workflow(workflow)
    described_class.perform_now(s_implement.runs.last.id)

    # All three steps got their Runs created + succeeded in this
    # one invocation — depth-first per Workflow.
    expect(s_implement.reload.state).to eq("succeeded")
    expect(s_summarize.reload.runs.count).to eq(1)
    expect(s_summarize.runs.last.state).to eq("succeeded")
    expect(s_pr_open.reload.runs.count).to eq(1)
    expect(s_pr_open.runs.last.state).to eq("succeeded")
  end

  it "does NOT enqueue downstream Runs through SolidQueue (inline dispatch)" do
    StepDispatcher.start_workflow(workflow)
    # The first Run was enqueued by start_workflow's normal path.
    # Reset the queue so we only see new enqueues from inline-chain
    # dispatch (there should be none).
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    expect {
      described_class.perform_now(s_implement.runs.last.id)
    }.not_to have_enqueued_job(RunJob)
  end

  it "does not overwrite a terminal state applied while the handler is running" do
    externally_failed_handler = Class.new(Steps::Base) do
      def call
        external = Run.find(run.id)
        external.fail!
        external.save!
      end
    end
    allow(Steps).to receive(:handler_for).and_return(externally_failed_handler)

    run = StepDispatcher.start_workflow(workflow)
    described_class.perform_now(run.id)

    expect(run.reload.state).to eq("failed")
    expect(s_implement.reload.state).to eq("failed")
    expect(workflow.reload.state).to eq("failed")
    expect(s_summarize.reload.runs).to be_empty
  end

  it "reconciles a pr_open success when a duplicate execution failed the Run before the handler returned" do
    job.update!(state: "running", pr_number: nil, branch_name: "syrus/issue-42-#{job.id}")
    workflow.update!(state: "running", started_at: 5.minutes.ago)
    s_implement.update_columns(state: "succeeded", started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
    s_summarize.update_columns(state: "succeeded", started_at: 4.minutes.ago, finished_at: 3.minutes.ago)
    s_pr_open.update_columns(state: "queued")
    run = s_pr_open.runs.create!(job: job, trigger_kind: workflow.trigger_kind)

    pr_open_race_handler = Class.new(Steps::Base) do
      def call
        JobPrLink.record!(job: run.job, role: JobPrLink::ROLE_LOCAL, pr_number: 321)
        JobLog.append!(run: run, chunk: 'pr_open: opened PR #321 ("Add greeting helper")')
        Run.find(run.id).update_columns(state: "failed", finished_at: Time.current)
        Step.find(run.step_id).update_columns(state: "failed", finished_at: Time.current)
        run.workflow.update_columns(state: "failed", finished_at: Time.current)
      end
    end
    allow(Steps).to receive(:handler_for).and_return(pr_open_race_handler)

    described_class.perform_now(run.id)

    expect(run.reload).to be_succeeded
    expect(s_pr_open.reload).to be_succeeded
    expect(workflow.reload).to be_succeeded
    expect(job.reload.pr_number).to eq(321)
    expect(run.job_logs.pluck(:chunk)).to include(
      "run reconciled after terminal success race: pr_open already recorded pr_number #321"
    )
  end

  it "skips a duplicate delivery when the same Run is already freshly running" do
    StepDispatcher.start_workflow(workflow)
    run = s_implement.runs.last
    run.update!(state: "running", started_at: 1.minute.ago, last_heartbeat_at: 1.minute.ago)

    expect(Steps).not_to receive(:handler_for)

    described_class.perform_now(run.id)

    expect(run.reload).to be_running
    expect(s_implement.reload).to be_queued
    expect(run.job_logs.reload).to be_empty
  end

  let(:conflicting_push) do
    Class.new(Steps::Base) do
      def call
        step.update!(details: step.details.merge("failure_code" => Steps::Push::RemoteBranchAdvancedRebaseConflict::FAILURE_CODE))
        raise Steps::Push::RemoteBranchAdvancedRebaseConflict, "remote branch advanced"
      end
    end
  end

  it "keeps a handled push conflict outside the failure limit when another worker must run the recovery" do
    AppSetting.current.update!(max_job_failures: 1)
    branch = Workflows::Base.follow_up_push(max_iterations: 2)
    recovery = Workflow.create!(job:, user: job.user, trigger_kind: "pr_comment", agent_provider: job.agent_provider,
      chain_template: [ branch.to_chain_template ])
    push = recovery.steps.create!(kind: "push", position: 0, details: { "try_id" => branch.id })
    allow(Steps).to receive(:handler_for).with("push").and_return(conflicting_push)

    # The test database has no Solid Queue heartbeats. Only the peer can run the agent.
    capabilities = { "os" => [ "linux" ] }
    check = WorkerEnvironmentSmoke::Checks.agent_cli_check_name(recovery.agent_provider)
    diagnostics = { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => [ check ] } }
    allow(WorkerCapabilities).to receive(:current).and_return(capabilities:, diagnostics:)
    local = { hostname: SyrusVersion.hostname, queues: [ "runs" ], capabilities:, capability_diagnostics: diagnostics }
    peer = local.merge(hostname: "peer", capability_diagnostics: { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => [] } })
    allow_any_instance_of(RunQueueResolver).to receive(:live_worker_payloads).and_return([ local, peer ])

    run = StepDispatcher.start_workflow(recovery)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    described_class.perform_now(run.id)

    expect(push.reload).to be_failed
    expect(recovery.reload).to have_attributes(state: "running", failure_count: 0)
    successor = recovery.steps.find_by!(kind: "push_agent_rebase").runs.sole
    expect(successor).to be_queued
    expect(RunJob).to have_been_enqueued.with(successor.id)
  end

  it "continues inline after a Try failure branch expands" do
    try_workflow = workflow_with_try_push_branch
    allow(Steps).to receive(:handler_for).with("push").and_return(conflicting_push)

    StepDispatcher.start_workflow(try_workflow)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    expect {
      described_class.perform_now(try_workflow.first_step.runs.last.id)
    }.not_to have_enqueued_job(RunJob)

    expect(try_workflow.reload).to be_succeeded
    expect(try_workflow.failure_count).to eq(0)
    expect(try_workflow.steps.order(:position).pluck(:kind, :state)).to eq([
      [ "summarize_amend", "succeeded" ],
      [ "push", "failed" ],
      [ "push_agent_rebase", "succeeded" ],
      [ "grader_fanout", "succeeded" ],
      [ "grader_collect", "succeeded" ],
      [ "push_after_rebase", "succeeded" ]
    ])
  end

  describe "adversarial review loop integration (implement is top-level; the loop starts with the review)" do
    before do
      stub_no_workflow_judges
      allow(RepoGradeLoopPlan).to receive(:from_syrus_yml).and_return(
        RepoGradeLoopPlan::Result.new(format_configured: true, generate_configured: true, graders_configured: true, source: ".syrus.yml", note: nil)
      )
    end

    it "continues after the final repair changes HEAD without another required review round" do
      AppSetting.current.update!(adversarial_review_rounds: 1)
      review_job = Factories.job_record(issue_number: 77, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)
      observed_parents = []

      install_adversarial_loop_handlers(observed_parents, review_verdicts: { 1 => "needs_work" })

      StepDispatcher.start_workflow(review_workflow)
      described_class.perform_now(review_workflow.first_step.runs.last.id)

      expect(review_workflow.reload).to be_succeeded
      expect(review_workflow.steps.where(kind: "implement").count).to eq(2)
      expect(review_workflow.steps.where(kind: "adversarial_review").count).to eq(1)
      expect(review_workflow.steps.where(kind: %w[format generate grader_fanout grader_collect summarize test_plan pr_open]).pluck(:state).uniq)
        .to eq([ "succeeded" ])
      review = review_workflow.steps.find_by!(kind: "adversarial_review")
      expect(review.details).to include("review_evidence_superseded" => true)
      exhaustion = review_workflow.artifact("review_budget_exhaustions").sole
      expect(exhaustion).to include(
        "review_kind" => "adversarial_review",
        "head_sha" => review_workflow.steps.where(kind: "implement").order(:position).last.runs.last.head_sha
      )
      warning = review_workflow.workflow_warnings.find_by!(kind: "required_review_budget_exhausted")
      expect(warning).to be_pending
      expect(warning.evidence).to include(exhaustion.except("recorded_at"))
      expect(observed_parents).to include(
        [ "implement_review", 1, nil ],
        [ "adversarial_review", 1, nil ],
        [ "implement_final", 2, "implement-1" ]
      )
    end

    it "continues without an exhaustion warning when the final repair leaves HEAD unchanged" do
      AppSetting.current.update!(adversarial_review_rounds: 1)
      review_job = Factories.job_record(issue_number: 79, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)

      install_adversarial_loop_handlers([], review_verdicts: { 1 => "needs_work" }, final_head_unchanged: true)

      StepDispatcher.start_workflow(review_workflow)
      described_class.perform_now(review_workflow.first_step.runs.last.id)

      expect(review_workflow.reload).to be_succeeded
      expect(review_workflow.steps.where(kind: "adversarial_review").count).to eq(1)
      expect(review_workflow.artifact("review_budget_exhaustions")).to be_nil
      expect(review_workflow.workflow_warnings.where(kind: "required_review_budget_exhausted")).to be_empty
      expect(review_workflow.steps.find_by!(kind: "adversarial_review").details)
        .not_to include("review_evidence_superseded")
    end

    it "bounds repeated required-review repairs and continues after the final round" do
      AppSetting.current.update!(adversarial_review_rounds: 2)
      review_job = Factories.job_record(issue_number: 78, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)
      observed_parents = []

      install_adversarial_loop_handlers(observed_parents)

      StepDispatcher.start_workflow(review_workflow)
      described_class.perform_now(review_workflow.first_step.runs.last.id)

      expect(review_workflow.reload).to be_succeeded
      # rounds: 2 seeks exactly two review opinions (the review-first fix: no longer
      # one review short) -- the third, budget-exhausted implement has no
      # review left to react to.
      expect(review_workflow.steps.where(kind: "adversarial_review").count).to eq(2)
      expect(review_workflow.steps.where(kind: %w[format generate grader_fanout grader_collect summarize test_plan pr_open]).pluck(:state).uniq)
        .to eq([ "succeeded" ])
      expect(review_workflow.workflow_warnings.where(kind: "required_review_budget_exhausted").count).to eq(1)
      expect(observed_parents).to include(
        [ "implement_review", 1, nil ],
        [ "adversarial_review", 1, nil ],
        [ "implement_review", 2, "implement-1" ],
        # AdversarialReview#parent_session_id resumes from the *previous
        # review's* own session (not the implement it's reviewing) once one
        # exists, so review 2 resumes review 1 rather than starting fresh.
        [ "adversarial_review", 2, "review-1" ],
        [ "implement_final", 3, "implement-2" ]
      )
    end

    it "runs straight to grading when the reviewer approves on the first round, without ever creating a repair implement" do
      AppSetting.current.update!(adversarial_review_rounds: 2)
      review_job = Factories.job_record(issue_number: 81, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)
      observed_parents = []

      install_adversarial_loop_handlers(observed_parents, review_verdicts: { 1 => "approved" })

      StepDispatcher.start_workflow(review_workflow)
      described_class.perform_now(review_workflow.first_step.runs.last.id)

      expect(review_workflow.reload).to be_succeeded
      expect(review_workflow.steps.order(:position).pluck(:kind, :state)).to eq([
        [ "prepare", "succeeded" ],
        [ "implement", "succeeded" ],
        [ "adversarial_review", "succeeded" ],
        [ "format", "succeeded" ],
        [ "generate", "succeeded" ],
        [ "grader_fanout", "succeeded" ],
        [ "grader_collect", "succeeded" ],
        [ "dependency_audit", "succeeded" ],
        [ "summarize", "succeeded" ],
        [ "test_plan", "succeeded" ],
        [ "pr_open", "succeeded" ]
      ])
      # Nothing to skip this time: the grade loop no longer leads with an
      # implement (it's check-first), so approving early doesn't need to
      # cancel anything — it just advances.
      expect(review_workflow.steps.where(kind: "implement").count).to eq(1)
      expect(review_workflow.steps.where(kind: "implement").first).to be_succeeded
      expect(observed_parents).to include(
        [ "implement_review", 1, nil ],
        [ "adversarial_review", 1, nil ]
      )
      expect(observed_parents.any? { |role, _iteration, _parent| role == "implement_final" }).to be(false)
    end

    it "hard-fails when the adversarial reviewer crashes and does not loop" do
      AppSetting.current.update!(adversarial_review_rounds: 2)
      review_job = Factories.job_record(issue_number: 79, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)
      install_adversarial_loop_handlers([], fail_role: "adversarial_review")

      StepDispatcher.start_workflow(review_workflow)

      expect {
        described_class.perform_now(review_workflow.first_step.runs.last.id)
      }.to raise_error(Steps::Base::StepFailed, "reviewer crashed")

      expect(review_workflow.reload).to be_failed
      expect(review_workflow.steps.where(kind: "implement").pluck(:iteration)).to eq([ 1 ])
      expect(review_workflow.steps.where(kind: "adversarial_review").pluck(:iteration, :state)).to eq([
        [ 1, "failed" ]
      ])
    end

    it "hard-fails when the top-level implement fails before the review loop ever runs" do
      AppSetting.current.update!(adversarial_review_rounds: 2)
      review_job = Factories.job_record(issue_number: 80, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)
      install_adversarial_loop_handlers([], fail_role: "implement_review")

      StepDispatcher.start_workflow(review_workflow)

      expect {
        described_class.perform_now(review_workflow.first_step.runs.last.id)
      }.to raise_error(Steps::Base::StepFailed, "implement crashed")

      expect(review_workflow.reload).to be_failed
      expect(review_workflow.steps.where(kind: "adversarial_review").first.runs).to be_empty
    end

    it "hard-fails when the final, budget-exhausted repair implement fails" do
      AppSetting.current.update!(adversarial_review_rounds: 2)
      review_job = Factories.job_record(issue_number: 82, state: "queued")
      review_workflow = Workflows::Initial.instantiate(job: review_job)
      install_adversarial_loop_handlers([], fail_role: "implement_final")

      StepDispatcher.start_workflow(review_workflow)

      expect {
        described_class.perform_now(review_workflow.first_step.runs.last.id)
      }.to raise_error(Steps::Base::StepFailed, "implement crashed")

      expect(review_workflow.reload).to be_failed
      # rounds: 2 seeks two review opinions before going repair-only, so the
      # budget-exhausted final repair is iteration 3 (implement 1, repair 2
      # paired with review 2, then this final repair).
      expect(review_workflow.steps.where(kind: "implement", iteration: 3).first.state).to eq("failed")
      expect(review_workflow.steps.where(kind: "adversarial_review").count).to eq(2)
    end
  end

  describe "failure handling" do
    let(:failing_handler_class) do
      Class.new(Steps::Base) do
        def call; raise Steps::Base::StepFailed, "agent broke"; end
      end
    end

    before { allow(Steps).to receive(:handler_for).and_return(failing_handler_class) }

    it "marks the Run + Step failed and increments the Workflow's failure_count" do
      StepDispatcher.start_workflow(workflow)
      run = s_implement.runs.last

      expect { described_class.perform_now(run.id) }.to raise_error(Steps::Base::StepFailed)

      run.reload
      s_implement.reload
      workflow.reload
      expect(run.state).to eq("failed")
      expect(s_implement.state).to eq("failed")
      expect(workflow.failure_count).to eq(1)
    end

    it "does NOT increment Job.failure_count (per-Workflow accounting now)" do
      StepDispatcher.start_workflow(workflow)
      expect {
        described_class.perform_now(s_implement.runs.last.id)
      }.to raise_error(Steps::Base::StepFailed)
      expect(job.reload.failure_count).to eq(0)
    end

    it "auto-fails the Workflow when failure_count crosses AppSetting.max_job_failures" do
      cap = AppSetting.max_job_failures

      cap.times do |i|
        # Fresh queued step+run for each retry attempt
        if i > 0
          fresh_step = Step.create!(workflow: workflow, kind: "manual", position: 100 + i)
          run = fresh_step.runs.create!(job: job, trigger_kind: "initial")
        else
          StepDispatcher.start_workflow(workflow)
          run = s_implement.runs.last
        end
        described_class.perform_now(run.id) rescue nil
      end

      expect(workflow.reload).to be_failed
    end

    it "captures a RunDiagnostic on step failure" do
      StepDispatcher.start_workflow(workflow)
      run = s_implement.runs.last
      expect {
        described_class.perform_now(run.id)
      }.to raise_error(Steps::Base::StepFailed)
      diag = run.reload.run_diagnostic
      expect(diag).to be_present
      expect(diag.error_class).to eq("Steps::Base::StepFailed")
      expect(diag.error_message).to include("agent broke")
    end

    it "continues inline when a failed grade step has loop budget remaining" do
      loop_wf = Workflow.create!(
        job: job,
        trigger_kind: "manual",
        chain_template: [
          { "type" => "loop", "max_iterations" => 2, "steps" => %w[ implement grade ] },
          { "type" => "step", "kind" => "summarize" },
          { "type" => "step", "kind" => "pr_open" }
        ]
      )
      implement = Step.create!(workflow: loop_wf, kind: "implement", position: 0, loop_id: "loop-a")
      grade = Step.create!(workflow: loop_wf, kind: "grade", position: 1, loop_id: "loop-a")
      summarize = Step.create!(workflow: loop_wf, kind: "summarize", position: 2)
      pr_open = Step.create!(workflow: loop_wf, kind: "pr_open", position: 3)
      implement.update!(next_step_id: grade.id)
      grade.update!(next_step_id: summarize.id)
      summarize.update!(next_step_id: pr_open.id)

      grade_attempts = 0
      handler_class = Class.new(Steps::Base) do
        define_method(:call) do
          if step.kind == "implement"
            ProviderSession.create!(run: run, session_id: "S-#{run.iteration}", transcript_jsonl: "{}\n")
          elsif step.kind == "grade"
            grade_attempts += 1
            raise Steps::Base::StepFailed, "grade failed" if grade_attempts == 1
          end
        end
      end
      allow(Steps).to receive(:handler_for).and_return(handler_class)

      StepDispatcher.start_workflow(loop_wf)
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear

      expect {
        described_class.perform_now(implement.runs.last.id)
      }.not_to have_enqueued_job(RunJob)

      second_implement = loop_wf.reload.steps.find_by!(kind: "implement", iteration: 2)
      expect(second_implement.runs.last.parent_session_id).to eq("S-1")
      expect(loop_wf).to be_succeeded
      expect(grade_attempts).to eq(2)
    end

    it "waits for the last ci_failure grader before running grader_collect and fails on its required failure" do
      AppSetting.current.update!(grade_max_iterations: 1)
      loop_id = "ci-grade-loop"
      ci_workflow = Workflow.create!(
        job: job,
        trigger_kind: "ci_failure",
        state: "running",
        chain_template: [
          {
            "type" => "retry_until",
            "max_iterations" => 1,
            "repair" => %w[ analyze_and_fix ],
            "check" => %w[ grader_fanout grader_collect ]
          },
          { "type" => "step", "kind" => "summarize_amend" }
        ]
      )
      fanout = Step.create!(workflow: ci_workflow, kind: "grader_fanout", position: 0, state: "succeeded", iteration: 1, loop_id: loop_id)
      fast_grader = Step.create!(
        workflow: ci_workflow,
        kind: "grader",
        position: 1,
        state: "queued",
        iteration: 1,
        loop_id: loop_id,
        details: { "name" => "lint", "required" => true }
      )
      last_grader = Step.create!(
        workflow: ci_workflow,
        kind: "grader",
        position: 2,
        state: "running",
        iteration: 1,
        loop_id: loop_id,
        details: { "name" => "rspec-ci", "required" => true }
      )
      collect = Step.create!(workflow: ci_workflow, kind: "grader_collect", position: 3, iteration: 1, loop_id: loop_id)
      summarize = Step.create!(workflow: ci_workflow, kind: "summarize_amend", position: 4)
      [ fanout, fast_grader, last_grader, collect ].each_cons(2) { |step, next_step| step.update!(next_step_id: next_step.id) }
      collect.update!(next_step_id: summarize.id)
      fast_run = fast_grader.runs.create!(job: job, trigger_kind: "ci_failure", agent_provider: ci_workflow.agent_provider)
      last_run = last_grader.runs.create!(job: job, trigger_kind: "ci_failure", agent_provider: ci_workflow.agent_provider)
      last_run.update!(state: "running", started_at: 1.minute.ago)

      collect_handler = Class.new(Steps::Base) do
        def call
          failed = workflow.steps.where(kind: "grader", state: "failed").map { |step| step.details["name"] }
          raise Steps::Base::StepFailed, "required graders failed: #{failed.join(', ')}" if failed.any?
        end
      end
      allow(Steps).to receive(:handler_for) do |kind|
        kind == "grader_collect" ? collect_handler : noop_handler_class
      end

      described_class.perform_now(fast_run.id)

      expect(collect.reload.runs).to be_empty
      expect(ci_workflow.reload).to be_running

      last_run.fail!
      last_run.save!

      expect(collect.reload.runs.count).to eq(1)
      expect(ci_workflow.reload).to be_running

      described_class.perform_now(collect.runs.last.id)

      expect(collect.reload).to be_failed
      expect(ci_workflow.reload).to be_failed
      expect(summarize.reload.runs).to be_empty
    end
  end

  describe "guards" do
    it "abandons the Run as cancelled if the Workflow is already terminal" do
      workflow.update!(state: "succeeded")
      StepDispatcher.start_workflow(workflow)
      run = s_implement.runs.last
      described_class.perform_now(run.id)
      expect(run.reload.state).to eq("cancelled")
    end

    it "abandons the Run as skipped if the Step is already terminal" do
      StepDispatcher.start_workflow(workflow)
      Step.suppress_cancel_cascade do
        s_implement.update!(state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
      end
      run = s_implement.runs.last
      described_class.perform_now(run.id)
      expect(run.reload.state).to eq("skipped")
      expect(workflow.reload).not_to be_cancelled
    end

    it "fails the Run with worker_died on re-entrancy (run already running)" do
      # No replacement is queued (the retry budget is spent), so RunJob itself
      # fails the Step and must carry the reason.
      allow_any_instance_of(Runs::LifecyclePropagation).to receive(:scheduled_in_place_step_retry?).and_return(true)
      StepDispatcher.start_workflow(workflow)
      run = s_implement.runs.last
      run.update!(state: "running", started_at: 1.hour.ago)
      described_class.perform_now(run.id)
      expect(run.reload.state).to eq("failed")
      expect(run.agent_outcome).to eq("worker_died")
      expect(s_implement.reload.failure_problem).to have_attributes(code: "worker_died", provenance: "structured")
      expect(s_implement.failure_problem.evidence).to include(run_id: run.id)
    end

    it "reconciles a completed pr_open run on re-entrancy instead of failing it" do
      job.update!(state: "running", pr_number: 123, branch_name: "syrus/issue-42-#{job.id}")
      workflow.update!(state: "running", started_at: 5.minutes.ago)
      s_implement.update_columns(state: "succeeded", started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
      s_summarize.update_columns(state: "succeeded", started_at: 4.minutes.ago, finished_at: 3.minutes.ago)
      s_pr_open.update_columns(state: "running", started_at: 2.minutes.ago)
      run = s_pr_open.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
      run.update!(state: "running", started_at: 2.minutes.ago, last_heartbeat_at: 2.minutes.ago)
      JobLog.append!(run: run, chunk: 'pr_open: opened PR #123 ("Add greeting helper")')

      described_class.perform_now(run.id)

      expect(run.reload).to be_succeeded
      expect(s_pr_open.reload).to be_succeeded
      expect(workflow.reload).to be_succeeded
      expect(job.reload).to be_implemented
    end

    # Regression: the guard accepted only the Job's creator, so an attempt a
    # claim had moved to the new owner was refused at its first step.
    it "executes a Run owned by the user who has taken over the Job" do
      claimant = Factories.user
      job.update_columns(owner_user_id: claimant.id)
      workflow.update_columns(user_id: claimant.id)
      run = StepDispatcher.start_workflow(workflow)
      run.update_columns(user_id: claimant.id)

      described_class.perform_now(run.id)

      expect(run.reload.agent_outcome).not_to eq("execution_owner_mismatch")
      expect(Steps).to have_received(:handler_for).at_least(:once)
    end

    it "refuses a Run whose owner differs from its workflow's" do
      claimant = Factories.user
      run = StepDispatcher.start_workflow(workflow)
      job.update_columns(owner_user_id: claimant.id)
      run.update_columns(user_id: claimant.id)

      described_class.perform_now(run.id)

      expect(run.reload.agent_outcome).to eq("execution_owner_mismatch")
      expect(run.step.reload.failure_problem.evidence).to include(reason: "execution_owner_mismatch")
    end

    it "refuses to execute a Run whose explicit owner does not match the Job owner" do
      other_user = Factories.user
      run = StepDispatcher.start_workflow(workflow)
      run.update_columns(user_id: other_user.id)

      described_class.perform_now(run.id)

      expect(run.reload.state).to eq("failed")
      expect(run.agent_outcome).to eq("execution_owner_mismatch")
      expect(Steps).not_to have_received(:handler_for)
    end
  end

  def install_adversarial_loop_handlers(
    observed_parents, fail_role: nil, review_verdicts: {}, final_head_unchanged: false
  )
    noop_handler = Class.new(Steps::Base) do
      def call; nil; end
    end

    implement_handler = Class.new(Steps::Implement) do
      define_method(:call) do
        role = step.next_step&.kind == "adversarial_review" ? "implement_review" : "implement_final"
        raise Steps::Base::StepFailed, "implement crashed" if fail_role == role

        observed_parents << [ role, step.iteration, parent_session_id ]
        head_sha = if role == "implement_final"
          final_head_unchanged ? "head-review-#{step.iteration - 1}" : "head-final-#{step.iteration}"
        else
          "head-review-#{step.iteration}"
        end
        run.update!(head_sha: head_sha)
        ProviderSession.create!(
          run: run,
          session_id: role == "implement_review" ? "implement-#{step.iteration}" : "implement-final",
          transcript_jsonl: "{}\n"
        )
      end
    end

    review_handler = Class.new(Steps::AdversarialReview) do
      define_method(:call) do
        raise Steps::Base::StepFailed, "reviewer crashed" if fail_role == "adversarial_review"

        observed_parents << [ "adversarial_review", step.iteration, parent_session_id ]
        ProviderSession.create!(
          run: run,
          session_id: "review-#{step.iteration}",
          transcript_jsonl: "{}\n"
        )
        verdict = review_verdicts[step.iteration]
        if verdict
          iterations = Array(workflow.artifact("adversarial_review_iterations"))
          iterations << {
            "iteration" => step.iteration,
            "critique" => verdict == "approved" ? "No blocking issues." : "Needs work.",
            "verdict" => verdict
          }
          workflow.set_artifact!("adversarial_review_iterations", iterations)
        end
      end
    end

    allow(Steps).to receive(:handler_for) do |kind|
      case kind
      when "implement"
        implement_handler
      when "adversarial_review"
        review_handler
      else
        noop_handler
      end
    end
  end

  def workflow_with_try_push_branch
    try_id = "try-push"
    Workflow.create!(
      job: job,
      trigger_kind: "pr_comment",
      chain_template: [
        { "type" => "step", "kind" => "summarize_amend" },
        {
          "type" => "try",
          "id" => try_id,
          "step" => "push",
          "on_failure" => {
            "remote_branch_advanced_rebase_conflict" => [
              { "type" => "step", "kind" => "push_agent_rebase" },
              {
                "type" => "retry_until",
                "max_iterations" => 2,
                "repair" => %w[ landing_fix ],
                "check" => %w[ grader_fanout grader_collect ],
                "repair_first" => false
              },
              { "type" => "step", "kind" => "push_after_rebase" }
            ]
          }
        }
      ]
    ).tap do |wf|
      summarize = Step.create!(workflow: wf, kind: "summarize_amend", position: 0)
      push = Step.create!(workflow: wf, kind: "push", position: 1, details: { "try_id" => try_id })
      summarize.update!(next_step_id: push.id)
    end
  end
end
