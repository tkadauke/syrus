require "rails_helper"

RSpec.describe WorkflowWorkspaceRecovery do
  let(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }
  let(:workspace) { instance_double(WorkflowWorkspace, path: Pathname("/tmp/recovered-workspace")) }
  let(:git) { instance_double(GitRunner) }
  let(:candidate) do
    described_class::Candidate.new(
      ref: "refs/syrus/checkpoints/runs/42",
      sha: "a" * 40,
      published_at: Time.current,
      id: 42,
      source: "run_checkpoint"
    )
  end

  before do
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    allow(workspace).to receive(:reconstruct_from!).with(candidate.ref)
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: workspace.path.to_s).and_return("#{candidate.sha}\n")
    allow(WorkflowWorkspaceLifecycle).to receive(:record_identity!)
  end

  it "resolves a recorded PR head without a workspace parent directory" do
    job.update!(pr_number: 17, mergeability_head_sha: candidate.sha)
    ref = "refs/pull/17/head"
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("remote")
    expect(git).to receive(:run).with("ls-remote", "remote", ref, chdir: Dir.tmpdir,
      env: { "GIT_TERMINAL_PROMPT" => "0" }).and_return("#{candidate.sha}\t#{ref}\n")
    expect(described_class.new(workflow:, workspace:, git:).retry_point).to have_attributes(source: "pr_head", sha: candidate.sha)
  end

  def pending_run_job(run, queue_name:)
    ensure_solid_queue_test_tables!
    job = SolidQueue::Job.create!(
      class_name: "RunJob",
      queue_name: queue_name,
      priority: 10,
      arguments: { "arguments" => [ run.id ] },
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    SolidQueue::ReadyExecution.create!(
      job: job,
      priority: job.priority,
      queue_name: job.queue_name,
      created_at: job.created_at
    )
    job
  end

  it "reconstructs the exact durable head and resumes stranded graders before their collector" do
    # The factory's initial Run would be resumed too; this example is about
    # the graders and their collector only.
    job.initial_run.update_columns(state: "succeeded", finished_at: 3.minutes.ago)
    grader_runs = 2.times.map do |index|
      step = workflow.steps.create!(
        kind: "grader", position: 97 + index, state: index.zero? ? "running" : "queued",
        started_at: index.zero? ? 2.minutes.ago : nil
      )
      step.runs.create!(
        job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
        state: index.zero? ? "running" : "queued", started_at: index.zero? ? 2.minutes.ago : nil
      )
    end
    step = workflow.steps.create!(kind: "grader_collect", position: 99, state: "running", started_at: 2.minutes.ago)
    collector = step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "running", started_at: 2.minutes.ago
    )
    stale_jobs = grader_runs.map { |run| pending_run_job(run, queue_name: "resume-dead-storage") }
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([ candidate ])

    expect {
      result = recovery.call
      expect(result).to have_attributes(status: "recovered", run: collector)
    }.to have_enqueued_job(RunJob).exactly(3).times

    enqueued_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs
    expect(enqueued_jobs.last(3).map { |entry| entry.fetch(:args).first }).to eq(
      grader_runs.map(&:id) + [ collector.id ]
    )
    expect(grader_runs.map { |run| run.reload.state }).to eq(%w[queued queued])
    expect(collector.reload).to be_queued
    expect(step.reload).to be_queued
    expect(SolidQueue::Job.where(id: stale_jobs.map(&:id))).to be_empty
    grader_runs.each do |run|
      replacements = enqueued_jobs.last(3).count { |entry| entry.fetch(:args).first == run.id }
      expect(replacements).to eq(1)
    end
    expect(WorkflowWorkspaceLifecycle).to have_received(:record_identity!).with(
      workflow, hostname: SyrusVersion.hostname, storage_key: WorkerStorageIdentity.queue_key,
      actor: "workspace_recovery"
    )
  end

  # Regression: recovery rebuilt the workspace on one worker and offered the
  # resumed security review to the whole pool. Another worker took it, cloned
  # the workspace fresh from the Job's branch -- without the checkpoint, so
  # without the implementation's earlier commits -- and the review failed to
  # freeze its evidence until the reconciler retried the whole workflow.
  it "resumes a stranded Run on the worker that reconstructed its workspace" do
    allow(WorkflowWorkspaceLifecycle).to receive(:record_identity!).and_call_original
    allow(SyrusVersion).to receive(:hostname).and_return("worker-recovering")
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-recovering")
    allow(InstanceVersion).to receive(:worker_queue_live?).and_call_original
    allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-storage-recovering").and_return(true)
    workflow.update_columns(worker_hostname: "worker-lost", worker_storage_key: "storage-lost")
    step = workflow.steps.create!(kind: "security_review", position: 99, state: "queued")
    review = step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: "queued"
    )
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([ candidate ])

    before_count = ActiveJob::Base.queue_adapter.enqueued_jobs.size
    expect(recovery.call).to have_attributes(status: "recovered", run: review)

    resumed = ActiveJob::Base.queue_adapter.enqueued_jobs.drop(before_count)
      .select { |entry| entry[:job] == RunJob && entry.fetch(:args).first == review.id }
    expect(resumed.map { |entry| entry[:queue] }).to eq([ "resume-storage-recovering" ])
    expect(workflow.reload).to have_attributes(worker_hostname: "worker-recovering", worker_storage_key: "storage-recovering")
  end

  # A review panel queues several non-grader Runs at once. Recovery requeued
  # only the last of them to the reconstructed workspace; the others kept
  # their queue jobs on the lost worker's resume queue, waiting for a
  # dead-queue repair that then offered them to the whole pool.
  it "resumes every stranded queued Run on the reconstructed workspace, not only the last" do
    job.initial_run.update_columns(state: "succeeded", finished_at: 3.minutes.ago)
    allow(WorkflowWorkspaceLifecycle).to receive(:record_identity!).and_call_original
    allow(SyrusVersion).to receive(:hostname).and_return("worker-recovering")
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-recovering")
    allow(InstanceVersion).to receive(:worker_queue_live?).and_call_original
    allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-storage-recovering").and_return(true)
    workflow.update_columns(worker_hostname: "worker-lost", worker_storage_key: "storage-lost")
    members = 2.times.map do |index|
      step = workflow.steps.create!(kind: "security_review", position: 98 + index, state: "queued",
                                    details: { "panel_member" => true, "panel_id" => "panel" })
      step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: "queued")
    end
    stale_jobs = members.map { |run| pending_run_job(run, queue_name: "resume-storage-lost") }
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([ candidate ])

    before_count = ActiveJob::Base.queue_adapter.enqueued_jobs.size
    expect(recovery.call).to have_attributes(status: "recovered")

    resumed = ActiveJob::Base.queue_adapter.enqueued_jobs.drop(before_count).select { |entry| entry[:job] == RunJob }
    expect(resumed.map { |entry| entry.fetch(:args).first }).to match_array(members.map(&:id))
    expect(resumed.map { |entry| entry[:queue] }.uniq).to eq([ "resume-storage-recovering" ])
    expect(SolidQueue::Job.where(id: stale_jobs.map(&:id))).to be_empty
  end

  # Regression: during a rolling deploy the reaper on another worker found
  # this workflow's workspace missing and replayed a grader that was still
  # running, so a second execution rebuilt its checkout under the live suite.
  it "does not replay a grader whose heartbeat shows it is still executing" do
    live_step = workflow.steps.create!(kind: "grader", position: 97, state: "running", started_at: 10.minutes.ago)
    live = live_step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 30.seconds.ago
    )
    stranded_step = workflow.steps.create!(kind: "grader", position: 98, state: "running", started_at: 40.minutes.ago)
    stranded = stranded_step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "running", started_at: 40.minutes.ago, last_heartbeat_at: 20.minutes.ago
    )
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([ candidate ])

    before_count = ActiveJob::Base.queue_adapter.enqueued_jobs.size
    expect(recovery.call).to have_attributes(status: "recovered")

    replayed = ActiveJob::Base.queue_adapter.enqueued_jobs.drop(before_count)
      .select { |entry| entry[:job] == RunJob }.map { |entry| entry.fetch(:args).first }
    expect(replayed).to include(stranded.id)
    expect(replayed).not_to include(live.id)
    expect(live.reload).to be_running
    expect(live_step.reload).to be_running
    expect(stranded.reload).to be_queued
  end

  # Production: a main-branch repair's worker died mid-preflight, and
  # recovery called the running preflight grader unsafe, failing the whole
  # attempt and discarding about an hour of preflight.
  it "reconstructs and resumes a main repair's stranded preflight graders" do
    preflight = workflow.steps.create!(kind: "preflight_grader", position: 97, state: "running", started_at: 40.minutes.ago)
    run = preflight.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "running", started_at: 40.minutes.ago, last_heartbeat_at: 30.minutes.ago
    )
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([ candidate ])

    expect(recovery.call).to have_attributes(status: "recovered")
    expect(run.reload).to be_queued
    expect(preflight.reload).to be_queued
  end

  it "refuses to replay an already-running mutable step" do
    step = workflow.steps.create!(kind: "implement", position: 99, state: "running", started_at: 2.minutes.ago)
    run = step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "running", started_at: 2.minutes.ago
    )
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([ candidate ])

    expect(recovery.call).to have_attributes(status: "retry_required", run: run)
    expect(run.reload).to be_running
  end

  it "requires a fresh retry when no durable implementation state exists" do
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(recovery).to receive(:durable_candidates).and_return([])

    result = recovery.call

    expect(result).to have_attributes(status: "retry_required")
    expect(result.message).to include("no durable source snapshot")
    expect(workspace).not_to have_received(:reconstruct_from!)
  end

  # Regression: a worker died mid-preflight under memory pressure, taking the
  # mutable workflow workspace with it. Every live Run was an immutable-checkout
  # grader that never reads that workspace, yet the failed reconstruction
  # failed the Workflow and cancelled 116 queued graders. With no live Run that
  # uses the workspace there is nothing to rebuild for: release the dead
  # worker's hold and resume the stranded graders elsewhere.
  context "when every live Run runs outside the workflow workspace" do
    before do
      allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
      job.repository.update!(distributed_workflow_dag_enabled: true)
      workflow.runs.update_all(state: "succeeded", finished_at: 10.minutes.ago)
      workflow.steps.update_all(state: "succeeded", finished_at: 10.minutes.ago)
      allow(WorkflowWorkspaceLifecycle).to receive(:clear_routing_affinity!)
    end

    def immutable_grader_run(position, state:)
      step = workflow.steps.create!(kind: "grader", position: position, state: state,
                                    placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
      step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: state)
    end

    it "releases the lost workspace and resumes the stranded graders instead of failing" do
      stranded = immutable_grader_run(90, state: "queued")
      stale = pending_run_job(stranded, queue_name: "resume-dead-storage")
      recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
      allow(recovery).to receive(:durable_candidates).and_return([])
      allow_any_instance_of(Run).to receive(:reenqueue!)

      result = recovery.call

      expect(result).to be_recovered
      expect(result.message).to include("no live Run uses the workflow workspace")
      expect(WorkflowWorkspaceLifecycle).to have_received(:clear_routing_affinity!).with(workflow, actor: "workspace_recovery", reason: anything)
      expect(SolidQueue::Job.where(id: stale.id)).not_to exist
    end

    # Recovery reads the active Runs up front. One that finished afterwards
    # was reset to queued and executed a second time.
    it "does not reset a Run that finished after recovery read it as running" do
      stranded = immutable_grader_run(90, state: "running")
      stale = Run.find(stranded.id)
      stranded.update_columns(state: "succeeded", finished_at: Time.current)
      stranded.step.update_columns(state: "succeeded", finished_at: Time.current)
      recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
      allow(stale).to receive(:reenqueue!)

      expect(recovery.requeue!(stale)).to be(false)

      expect(stranded.reload).to be_succeeded
      expect(stranded.step.reload).to be_succeeded
      expect(stale).not_to have_received(:reenqueue!)
    end

    it "still requires a fresh retry when a live Run needs the workspace" do
      immutable_grader_run(90, state: "queued")
      pinned = workflow.steps.create!(kind: "implement", position: 95, state: "running")
      pinned.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, state: "running")
      recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
      allow(recovery).to receive(:durable_candidates).and_return([])

      expect(recovery.call).to have_attributes(status: "retry_required")
      expect(WorkflowWorkspaceLifecycle).not_to have_received(:clear_routing_affinity!)
    end
  end

  it "rejects a valid snapshot that predates the latest successful mutation" do
    implementation_sha = "b" * 40
    source_sha = "c" * 40
    implement_step = workflow.steps.create!(kind: "implement", position: 90, state: "succeeded", finished_at: 2.minutes.ago)
    implement_step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "succeeded", head_sha: implementation_sha, finished_at: 2.minutes.ago
    )
    snapshot = WorkflowSourceSnapshot.create!(
      workflow: workflow, creator_step: implement_step, source_sha: source_sha,
      source_ref: "refs/syrus/source-snapshots/stale", tree_sha: "d" * 40,
      published_at: 1.minute.ago
    )
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(WorkflowSourceSnapshots).to receive(:current_for).with(workflow).and_return(snapshot)
    allow(recovery).to receive(:remote_sha).with(snapshot.source_ref).and_return(source_sha)
    allow(recovery).to receive(:remote_sha).with("refs/heads/#{job.branch_name}").and_return(nil)

    expect(recovery.durable_candidates).to be_empty
  end

  it "accepts a published checkpoint at the latest successful mutation head" do
    implementation_sha = "e" * 40
    implement_step = workflow.steps.create!(kind: "implement", position: 90, state: "succeeded", finished_at: 2.minutes.ago)
    implement_run = implement_step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
      state: "succeeded", head_sha: implementation_sha, finished_at: 2.minutes.ago
    )
    checkpoint = RunCheckpoint.create!(
      run: implement_run, workflow: workflow, step: implement_step, job: job,
      repository: job.repository, user: job.user, step_kind: "implement",
      commit_sha: implementation_sha, remote_ref: RunCheckpoint.remote_ref_for(implement_run),
      status: "published", published_at: 1.minute.ago
    )
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(WorkflowSourceSnapshots).to receive(:current_for).with(workflow).and_return(nil)
    allow(recovery).to receive(:remote_sha).with(checkpoint.remote_ref).and_return(implementation_sha)
    allow(recovery).to receive(:remote_sha).with("refs/heads/#{job.branch_name}").and_return(nil)

    expect(recovery.durable_candidates).to contain_exactly(
      have_attributes(source: "run_checkpoint", sha: implementation_sha)
    )
  end

  # Regression: `Workflow#runs` is ordered by created_at ascending, and the
  # latest-mutation query appended its own order to that one, so it answered
  # with the *oldest* mutation. A stacked child whose work had been replayed
  # onto its parent (stack_base_agent_rebase) was rebuilt on a fresh worker
  # from its first implement checkpoint instead, and the trailing pr_open
  # replayed that stale head onto the parent again and conflicted.
  it "rebuilds from the newest mutation head, not the first implement's checkpoint" do
    first_sha = "1" * 40
    repaired_sha = "2" * 40
    checkpoints = [
      [ "implement", 90, first_sha, 30.minutes.ago ],
      [ "stack_base_agent_rebase", 91, repaired_sha, 5.minutes.ago ]
    ].map do |kind, position, sha, at|
      step = workflow.steps.create!(kind: kind, position: position, state: "succeeded", finished_at: at)
      run = step.runs.create!(
        job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
        state: "succeeded", head_sha: sha, created_at: at - 1.minute, finished_at: at
      )
      RunCheckpoint.create!(
        run: run, workflow: workflow, step: step, job: job, repository: job.repository, user: job.user,
        step_kind: kind, commit_sha: sha, remote_ref: RunCheckpoint.remote_ref_for(run),
        status: "published", published_at: at
      )
    end
    recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
    allow(WorkflowSourceSnapshots).to receive(:current_for).with(workflow).and_return(nil)
    checkpoints.each { |checkpoint| allow(recovery).to receive(:remote_sha).with(checkpoint.remote_ref).and_return(checkpoint.commit_sha) }
    allow(recovery).to receive(:remote_sha).with("refs/heads/#{job.branch_name}").and_return(nil)

    expect(described_class.latest_mutation_head(workflow)).to eq(repaired_sha)
    expect(recovery.mutation_recovery_point).to have_attributes(source: "run_checkpoint", sha: repaired_sha)
  end

  # Between a successful prepare and the first commit, a workflow has no
  # snapshot, no published checkpoint and no branch of its own. That is the
  # normal state of a freshly prepared Job, and without a candidate here the
  # ordinary event of "the worker holding a just-prepared workspace was
  # replaced" failed the workflow instead of simply re-preparing it.
  describe "a workflow that has not committed anything yet" do
    let(:base_sha) { "f" * 40 }

    def recovery_with_base_branch_only
      recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
      allow(WorkflowSourceSnapshots).to receive(:current_for).with(workflow).and_return(nil)
      allow(recovery).to receive(:remote_sha).with("refs/heads/#{job.branch_name}").and_return(nil)
      allow(recovery).to receive(:remote_sha)
        .with("refs/heads/#{job.effective_base_branch}").and_return(base_sha)
      recovery
    end

    it "recovers from the base branch prepare itself checked out" do
      expect(recovery_with_base_branch_only.durable_candidates).to contain_exactly(
        have_attributes(source: "base_branch", ref: "refs/heads/#{job.effective_base_branch}", sha: base_sha)
      )
    end

    it "reconstructs rather than failing the workflow" do
      recovery = recovery_with_base_branch_only
      allow(workspace).to receive(:reconstruct_from!).with("refs/heads/#{job.effective_base_branch}")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: workspace.path.to_s).and_return("#{base_sha}\n")

      expect(recovery.call).to have_attributes(status: "recovered")
      expect(workspace).to have_received(:reconstruct_from!).with("refs/heads/#{job.effective_base_branch}")
    end

    # Once any mutation has succeeded the base branch is categorically wrong:
    # reconstructing from it would grade or publish a checkout with the
    # implementation missing.
    it "is withdrawn as soon as a mutation has succeeded" do
      implement_step = workflow.steps.create!(kind: "implement", position: 90, state: "succeeded", finished_at: 2.minutes.ago)
      implement_step.runs.create!(
        job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
        state: "succeeded", head_sha: "a" * 40, finished_at: 2.minutes.ago
      )
      recovery = described_class.new(workflow: workflow, workspace: workspace, git: git)
      allow(WorkflowSourceSnapshots).to receive(:current_for).with(workflow).and_return(nil)
      allow(recovery).to receive(:remote_sha).with("refs/heads/#{job.branch_name}").and_return(nil)

      expect(recovery.durable_candidates).to be_empty
    end

    # The Job's own branch is the more specific ref, so a tie at the same
    # timestamp has to resolve to it rather than to the base.
    it "ranks below the Job's own branch" do
      branch_sha = "9" * 40
      # The factory Job has no branch yet, which is the case above. Here the
      # branch exists remotely, so both candidates are available at the same
      # timestamp and the ordering is what is under test.
      job.update_columns(branch_name: "syrus/job-42")
      recovery = described_class.new(workflow: workflow.reload, workspace: workspace, git: git)
      allow(WorkflowSourceSnapshots).to receive(:current_for).with(workflow).and_return(nil)
      allow(recovery).to receive(:remote_sha).with("refs/heads/syrus/job-42").and_return(branch_sha)
      allow(recovery).to receive(:remote_sha)
        .with("refs/heads/#{job.effective_base_branch}").and_return(base_sha)

      best = recovery.durable_candidates.max_by { |entry| [ entry.published_at, entry.id ] }
      expect(best).to have_attributes(source: "durable_branch", sha: branch_sha)
    end
  end
end
