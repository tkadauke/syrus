require "rails_helper"
require "rbconfig"
require "timeout"
require "tmpdir"

RSpec.describe WorkflowWorkspacePruneJob do
  include GithubBranchCleanup

  let(:data_root) { Dir.mktmpdir("syrus-prune-data") }

  around do |example|
    previous_root = ENV["SYRUS_DATA_ROOT"]
    ENV["SYRUS_DATA_ROOT"] = data_root
    example.run
  ensure
    ENV["SYRUS_DATA_ROOT"] = previous_root
    FileUtils.rm_rf(data_root)
  end

  before do
    allow(InstanceVersion).to receive(:worker_queue_live?).and_call_original
    # Stub filesystem cleanup so DB-sweep examples exercise query logic
    # without touching disk. WorkflowWorkspace.cleanup_for is tested
    # separately in the WorkflowWorkspace spec.
    allow(WorkflowWorkspace).to receive(:cleanup_for) do |wf|
      wf.update_columns(cleaned_up_at: Time.current)
    end
  end

  def make_workflow(state:, finished_at: nil, cleaned_up_at: nil, trigger_kind: "initial")
    job = Factories.job
    wf  = Workflow.create!(job: job, trigger_kind: trigger_kind)
    wf.update_columns(state: state, finished_at: finished_at, cleaned_up_at: cleaned_up_at)
    wf
  end

  def make_infra_workflow(state:, finished_at: nil, cleaned_up_at: nil)
    user = Factories.user
    repo = Factories.repository(user: user)
    infra_job = Job.create!(
      user: user,
      owner_user: user,
      repository: repo,
      kind: "main_grader",
      issue_title: "main_grader:abc123"
    )
    wf = Workflow.create!(job: infra_job, trigger_kind: "main_grader", user: user)
    wf.update_columns(state: state, finished_at: finished_at, cleaned_up_at: cleaned_up_at)
    wf
  end

  # ---- db_sweep: succeeded / cancelled use short retention --------

  it "db_sweep cleans succeeded workflows past RETAIN_AFTER_SUCCESS_OR_CANCEL" do
    old = make_workflow(
      state: "succeeded",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago
    )
    expect { described_class.perform_now }.to change { old.reload.cleaned_up_at }.from(nil).to(be_present)
  end

  it "db_sweep cleans cancelled workflows past RETAIN_AFTER_SUCCESS_OR_CANCEL" do
    old = make_workflow(
      state: "cancelled",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago
    )
    expect { described_class.perform_now }.to change { old.reload.cleaned_up_at }.from(nil).to(be_present)
  end

  it "db_sweep leaves succeeded workflows inside the short retention window alone" do
    recent = make_workflow(state: "succeeded", finished_at: 1.minute.ago)
    expect { described_class.perform_now }.not_to change { recent.reload.cleaned_up_at }
  end

  # ---- db_sweep: failed uses long retention -----------------------

  it "db_sweep cleans failed workflows past RETAIN_AFTER_FAILURE" do
    old = make_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_FAILURE + 1.day).ago
    )
    expect { described_class.perform_now }.to change { old.reload.cleaned_up_at }.from(nil).to(be_present)
  end

  it "db_sweep does not clean failed workflows inside RETAIN_AFTER_FAILURE (retry window)" do
    recent = make_workflow(state: "failed", finished_at: 1.hour.ago)
    expect { described_class.perform_now }.not_to change { recent.reload.cleaned_up_at }
  end

  it "db_sweep does not clean failed workflows that finished after succeeded short-window but before failure long-window" do
    mid = make_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.hour).ago
    )
    expect { described_class.perform_now }.not_to change { mid.reload.cleaned_up_at }
  end

  it "db_sweep skips already-cleaned-up workflows" do
    already = make_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_FAILURE + 1.day).ago,
      cleaned_up_at: 1.day.ago
    )
    expect { described_class.perform_now }.not_to change { already.reload.cleaned_up_at }
  end

  it "db_sweep skips active workflows even if they're old" do
    active = make_workflow(state: "running", finished_at: nil)
    expect { described_class.perform_now }.not_to change { active.reload.cleaned_up_at }
  end

  it "db_sweep purges prepared source snapshot archives past their TTL" do
    workflow = make_workflow(state: "running", finished_at: nil)
    step = Step.create!(workflow: workflow, kind: "grader_fanout", position: 0, state: "succeeded")
    snapshot = WorkflowSourceSnapshot.create!(
      workflow: workflow,
      creator_step: step,
      source_sha: "abc123",
      source_ref: "refs/heads/syrus/source-snapshots/test",
      tree_sha: "tree123",
      published_at: described_class::RETAIN_PREPARED_SOURCE_ARCHIVES.ago - 1.minute
    )
    snapshot.prepared_workspace_archive.attach(
      io: StringIO.new("archive"),
      filename: "prepared.tar.gz",
      content_type: "application/gzip"
    )

    described_class.perform_now

    expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
  end

  it "db_sweep keeps recent prepared source snapshot archives" do
    workflow = make_workflow(state: "running", finished_at: nil)
    step = Step.create!(workflow: workflow, kind: "grader_fanout", position: 0, state: "succeeded")
    snapshot = WorkflowSourceSnapshot.create!(
      workflow: workflow,
      creator_step: step,
      source_sha: "abc123",
      source_ref: "refs/heads/syrus/source-snapshots/test",
      tree_sha: "tree123",
      published_at: 1.minute.ago
    )
    snapshot.prepared_workspace_archive.attach(
      io: StringIO.new("archive"),
      filename: "prepared.tar.gz",
      content_type: "application/gzip"
    )

    described_class.perform_now

    expect(snapshot.reload.prepared_workspace_archive).to be_attached
  end

  it "db_sweep defers a terminal workflow while a spawned process is still active" do
    workflow = make_workflow(
      state: "succeeded",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago
    )
    step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "succeeded",
                        started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run = step.runs.create!(job: workflow.job, trigger_kind: "initial", state: "succeeded",
                            started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    SpawnedProcess.create!(
      kind: "agent",
      command: "codex exec",
      hostname: "worker-a",
      started_at: 2.minutes.ago,
      run: run,
      workflow: workflow
    )

    described_class.perform_now

    expect(workflow.reload.cleaned_up_at).to be_nil
  end

  # ---- db_sweep: failed non-latest pruned immediately ----

  it "db_sweep cleans a non-latest failed workflow immediately (regardless of finished_at)" do
    job = Factories.job
    older_wf = Workflow.create!(job: job, trigger_kind: "initial")
    newer_wf = Workflow.create!(job: job, trigger_kind: "retry")
    # finished_at just 5 minutes ago — well inside any retry window
    older_wf.update_columns(state: "failed", finished_at: 5.minutes.ago)
    newer_wf.update_columns(state: "failed", finished_at: 1.minute.ago)

    described_class.perform_now

    expect(older_wf.reload.cleaned_up_at).to be_present
    expect(newer_wf.reload.cleaned_up_at).to be_nil
  end

  it "db_sweep cleans the latest failed workflow when the job is closed, past the short window" do
    job = Factories.job
    wf = Workflow.create!(job: job, trigger_kind: "initial")
    wf.update_columns(state: "failed", finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago)
    job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "pr_merged")

    expect { described_class.perform_now }.to change { wf.reload.cleaned_up_at }.from(nil).to(be_present)
  end

  it "db_sweep leaves the latest failed workflow alone when the job is closed but within the short window" do
    job = Factories.job
    wf = Workflow.create!(job: job, trigger_kind: "initial")
    wf.update_columns(state: "failed", finished_at: 30.minutes.ago)
    job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "pr_merged")

    expect { described_class.perform_now }.not_to change { wf.reload.cleaned_up_at }
  end

  it "db_sweep leaves the latest failed workflow when the job is open, within the 7-day window" do
    job = Factories.job
    wf = Workflow.create!(job: job, trigger_kind: "initial")
    wf.update_columns(state: "failed", finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.hour).ago)
    # job is in "running" (open) state — the operator may still retry

    expect { described_class.perform_now }.not_to change { wf.reload.cleaned_up_at }
  end

  # ---- db_sweep: failed infrastructure uses short retention -------

  it "db_sweep cleans a failed infrastructure workflow past RETAIN_AFTER_SUCCESS_OR_CANCEL" do
    old = make_infra_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago
    )
    expect { described_class.perform_now }.to change { old.reload.cleaned_up_at }.from(nil).to(be_present)
  end

  it "db_sweep leaves a failed infrastructure workflow inside RETAIN_AFTER_SUCCESS_OR_CANCEL alone" do
    recent = make_infra_workflow(state: "failed", finished_at: 1.minute.ago)
    expect { described_class.perform_now }.not_to change { recent.reload.cleaned_up_at }
  end

  it "db_sweep does NOT hold a failed infrastructure workflow for RETAIN_AFTER_FAILURE (no retry)" do
    # A failed infrastructure workflow finished just past the short window but
    # well inside the long failure window — it must be swept, not held.
    mid = make_infra_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.hour).ago
    )
    expect { described_class.perform_now }.to change { mid.reload.cleaned_up_at }.from(nil).to(be_present)
  end

  it "db_sweep still holds a failed non-infrastructure workflow inside RETAIN_AFTER_FAILURE" do
    mid = make_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.hour).ago
    )
    expect { described_class.perform_now }.not_to change { mid.reload.cleaned_up_at }
  end

  # ---- filesystem_sweep -------------------------------------------

  # For filesystem_sweep tests we need real disk state, so un-stub
  # WorkflowWorkspace.cleanup_for for the examples below.

  it "filesystem_sweep removes a directory whose Workflow no longer exists in the DB" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    orphan_path = Pathname.new(data_root).join("workflows", "99999999")
    FileUtils.mkdir_p(orphan_path.to_s)

    described_class.perform_now

    expect(orphan_path).not_to exist
  end

  it "filesystem_sweep removes a succeeded workflow dir past the short retention" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    wf = make_workflow(
      state: "succeeded",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago
    )
    wf_path = Pathname.new(data_root).join("workflows", wf.id.to_s)
    FileUtils.mkdir_p(wf_path.to_s)

    described_class.perform_now

    expect(wf_path).not_to exist
    expect(wf.reload.cleaned_up_at).to be_present
  end

  it "filesystem_sweep leaves a failed workflow dir inside the retry retention window" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    wf = make_workflow(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.hour).ago
    )
    wf_path = Pathname.new(data_root).join("workflows", wf.id.to_s)
    FileUtils.mkdir_p(wf_path.to_s)

    described_class.perform_now

    expect(wf_path).to exist
  end

  it "filesystem_sweep removes a non-latest failed workflow dir immediately" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    job = Factories.job
    older_wf = Workflow.create!(job: job, trigger_kind: "initial")
    newer_wf = Workflow.create!(job: job, trigger_kind: "retry")
    older_wf.update_columns(state: "failed", finished_at: 5.minutes.ago)
    newer_wf.update_columns(state: "failed", finished_at: 1.minute.ago)

    older_path = Pathname.new(data_root).join("workflows", older_wf.id.to_s)
    FileUtils.mkdir_p(older_path.to_s)

    described_class.perform_now

    expect(older_path).not_to exist
    expect(older_wf.reload.cleaned_up_at).to be_present
  end

  it "filesystem_sweep cannot remove a workflow checkout while a ProcessRunner subprocess is still using it even with stale DB state" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    job = Factories.job
    older_wf = Workflow.create!(job: job, trigger_kind: "initial")
    newer_wf = Workflow.create!(job: job, trigger_kind: "retry")
    older_wf.update_columns(state: "failed", finished_at: 5.minutes.ago)
    newer_wf.update_columns(state: "failed", finished_at: 1.minute.ago)

    older_path = Pathname.new(data_root).join("workflows", older_wf.id.to_s)
    FileUtils.mkdir_p(older_path.to_s)
    older_path.join("Gemfile").write("source 'https://rubygems.org'\n")

    # Hold the subprocess in its checkout until the first sweep has finished.
    gate = Pathname.new(data_root).join("release")
    File.mkfifo(gate)
    release = File.open(gate, "r+")
    ready = Queue.new
    runner_thread = Thread.new do
      ProcessRunner.new(
        env: {},
        command: [ RbConfig.ruby, "-e", "STDOUT.sync = true; puts 'ready'; File.open(ARGV.fetch(0)) { |io| io.read(1) }", gate.to_s ],
        mounts: ProcessRunner.mounts(older_path),
        network: "grader",
        timeout: 120,
        on_output_line: ->(line) { ready << line if line.include?("ready") }
      ).run
    end
    Timeout.timeout(60, Timeout::Error, "workspace subprocess never reported ready") { ready.pop }

    described_class.perform_now("filesystem")

    expect(older_path).to exist
    expect(older_path.join("Gemfile")).to exist
    expect(older_wf.reload.cleaned_up_at).to be_nil

    release.syswrite("1")
    runner_thread.value
    described_class.perform_now("filesystem")

    expect(older_path).not_to exist
    expect(older_wf.reload.cleaned_up_at).to be_present
  ensure
    release&.syswrite("1") if runner_thread&.alive?
    runner_thread&.join
    release&.close
  end

  it "filesystem_sweep removes the latest failed workflow dir when the job is closed, past the short window" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    job = Factories.job
    wf = Workflow.create!(job: job, trigger_kind: "initial")
    wf.update_columns(state: "failed", finished_at: (described_class::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.minute).ago)
    job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "pr_merged")

    wf_path = Pathname.new(data_root).join("workflows", wf.id.to_s)
    FileUtils.mkdir_p(wf_path.to_s)

    described_class.perform_now

    expect(wf_path).not_to exist
  end

  it "filesystem_sweep removes a leaked workspace whose stack_agent_rebase head was never durable" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    wf = make_workflow(state: "succeeded", finished_at: 2.days.ago, cleaned_up_at: 1.day.ago)
    wf.job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "pr_merged")
    step = wf.steps.create!(kind: "stack_agent_rebase", position: 0, state: "succeeded")
    step.runs.create!(job: wf.job, trigger_kind: "stack_rebase", state: "succeeded", head_sha: "a" * 40)
    wf_path = Pathname.new(data_root).join("workflows", wf.id.to_s)
    FileUtils.mkdir_p(wf_path.to_s)
    wf_path.join("leftover.txt").write("leaked")

    described_class.perform_now

    expect(wf_path).not_to exist
  end

  it "filesystem_sweep removes already-cleaned terminal workflow dirs left on this worker by distributed graders" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return("local-storage")
    allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-remote-storage").and_return(true)

    wf = make_workflow(
      state: "succeeded",
      finished_at: 5.minutes.ago,
      cleaned_up_at: 4.minutes.ago
    )
    wf.update_columns(worker_storage_key: "remote-storage", worker_hostname: "remote-worker")
    scratch_path = Pathname.new(data_root).join(WorkflowWorkspace::SCRATCH_DIR, wf.id.to_s)
    checkout_path = scratch_path.join("immutable-checkouts", "steps", "123")
    FileUtils.mkdir_p(checkout_path.to_s)
    checkout_path.join("artifact.txt").write("left behind by distributed grader")

    described_class.perform_now

    expect(scratch_path).not_to exist
    expect(wf.reload.cleaned_up_at).to be_present
  end

  # The scratch tree is the only thing a worker that ran nothing but graders
  # for a workflow has on disk. Sweeping the workspace root alone never
  # visited that worker's leftovers, so they grew until the PVC filled.
  it "filesystem_sweep removes a destroyed workflow's grader scratch with no workspace beside it" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original

    scratch_path = Pathname.new(data_root).join(WorkflowWorkspace::SCRATCH_DIR, "99999123")
    FileUtils.mkdir_p(scratch_path.join("immutable-checkouts", "steps", "123").to_s)

    described_class.perform_now

    expect(scratch_path).not_to exist
  end

  # Regression: a successful mutation Run whose commits are not provably
  # durable defers workspace cleanup. That gate also kept every scratch tree
  # -- grader checkouts of tens of gigabytes each -- including on workers with
  # no workspace at all, where the check ran git in a missing directory and
  # failed with ENOENT on every pass, filling a worker's disk.
  describe "scratch beside a workspace that cleanup must keep" do
    before { allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original }

    def undurable_workflow(**attrs)
      make_workflow(state: "succeeded", finished_at: 3.hours.ago, **attrs).tap do |wf|
        step = Step.create!(workflow: wf, kind: "implement", position: 0, state: "succeeded")
        step.runs.create!(job: wf.job, trigger_kind: wf.trigger_kind, state: "succeeded", head_sha: "a" * 40)
      end
    end

    def scratch_for(wf)
      Pathname.new(data_root).join(WorkflowWorkspace::SCRATCH_DIR, wf.id.to_s).tap do |scratch|
        FileUtils.mkdir_p(scratch.join("immutable-checkouts", "steps", "1"))
      end
    end

    it "removes the scratch of a cleaned-up workflow with no workspace on this worker" do
      wf = undurable_workflow(cleaned_up_at: 2.hours.ago)
      scratch = scratch_for(wf)

      described_class.new.perform("filesystem")

      expect(scratch).not_to exist
    end

    it "removes the scratch but keeps a workspace whose commits are not durable" do
      wf = undurable_workflow
      workspace = Pathname.new(data_root).join("workflows", wf.id.to_s)
      FileUtils.mkdir_p(workspace.join(".git"))
      scratch = scratch_for(wf)
      allow_any_instance_of(WorkflowWorkspace).to receive(:undurable_successful_mutation_run).and_return(wf.runs.sole)

      described_class.new.perform("filesystem")

      expect(scratch).not_to exist
      expect(workspace).to exist
      expect(wf.reload.cleaned_up_at).to be_nil
    end
  end

  it "filesystem_sweep keeps retryable failed workflow dirs on this worker inside the retry window" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return("local-storage")
    allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-remote-storage").and_return(true)

    wf = make_workflow(
      state: "failed",
      finished_at: 1.hour.ago,
      cleaned_up_at: nil
    )
    wf.update_columns(worker_storage_key: "remote-storage", worker_hostname: "remote-worker")
    wf_path = Pathname.new(data_root).join("workflows", wf.id.to_s)
    checkout_path = wf_path.join(".syrus", "immutable-checkouts", "steps", "123")
    FileUtils.mkdir_p(checkout_path.to_s)
    checkout_path.join("artifact.txt").write("retryable")

    described_class.perform_now

    expect(wf_path).to exist
    expect(wf.reload.cleaned_up_at).to be_nil
  end

  it "filesystem_sweep is a no-op when the workflows/ dir does not exist" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    # data_root has no workflows/ subdir — should not raise
    expect { described_class.perform_now }.not_to raise_error
  end

  it "is a no-op when nothing is prunable" do
    recent = make_workflow(state: "failed", finished_at: 1.hour.ago)
    path = WorkflowWorkspace.path_for(recent)
    FileUtils.mkdir_p(path)
    described_class.perform_now

    expect(path).to exist
    expect(recent.reload.cleaned_up_at).to be_nil
  end

  # ---- db_sweep: branch deletion on failed workflow cleanup --------

  def make_failed_workflow_with_branch(branch_name: "syrus/test-branch", branch_deleted_at: nil, job_state: "closed",
                                       kind: "issue", external_pr_number: nil, external_pr_fork: false)
    user = Factories.user(github_token: "ghp_test")
    repo = Factories.repository(user: user, owner: "acme", name: "widgets")
    job = Job.create!(
      user: user,
      owner_user: user,
      repository: repo,
      issue_number: (42 unless kind == "external_pr"),
      kind: kind,
      state: kind == "external_pr" ? "implemented" : "triaging",
      external_pr_number: external_pr_number,
      external_pr_fork: external_pr_fork,
      branch_name: branch_name,
      branch_deleted_at: branch_deleted_at
    )
    wf = Workflow.create!(job: job, trigger_kind: "initial", user: user)
    job.update_columns(state: job_state, finished_at: 1.hour.ago)
    wf.update_columns(
      state: "failed",
      finished_at: (described_class::RETAIN_AFTER_FAILURE + 1.day).ago
    )
    [job, wf]
  end

  it "db_sweep deletes the branch and stamps branch_deleted_at when a failed workflow is past retention and the job is closed with a branch" do
    job, _wf = make_failed_workflow_with_branch
    stub_branch_cleanup(sha: "owned-sha")

    described_class.perform_now

    expect(a_request(:delete, branch_url(job.branch_name))).to have_been_made
    expect(job.reload.branch_deleted_at).to be_present
  end

  it "db_sweep does not delete a closed external PR Job branch" do
    job, _wf = make_failed_workflow_with_branch(
      branch_name: "syrus/contributor-branch",
      kind: "external_pr",
      external_pr_number: 17,
      external_pr_fork: false
    )
    delete_stub = stub_request(
      :delete,
      "https://api.github.com/repos/acme/widgets/git/refs/heads/syrus/contributor-branch"
    )

    described_class.perform_now

    expect(delete_stub).not_to have_been_requested
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "db_sweep does not delete the branch when the job is not closed" do
    job, _wf = make_failed_workflow_with_branch(job_state: "running")
    stub_branch_cleanup(sha: "owned-sha")

    described_class.perform_now

    expect(a_request(:delete, branch_refs)).not_to have_been_made
  end

  it "db_sweep does not delete the branch when branch_deleted_at is already set" do
    job, _wf = make_failed_workflow_with_branch(branch_deleted_at: 1.hour.ago)
    stub_branch_cleanup(sha: "owned-sha")

    described_class.perform_now

    expect(a_request(:delete, branch_refs)).not_to have_been_made
  end

  it "db_sweep does not delete the branch when branch_name is blank" do
    job, _wf = make_failed_workflow_with_branch(branch_name: nil)
    stub_branch_cleanup(sha: "owned-sha")

    described_class.perform_now

    expect(a_request(:delete, branch_refs)).not_to have_been_made
  end

  it "db_sweep logs a warning and continues when delete_branch raises" do
    job, _wf = make_failed_workflow_with_branch
    stub_branch_cleanup(sha: "owned-sha")
    stub_request(:delete, branch_url(job.branch_name)).to_raise(StandardError.new("network failure"))
    allow(Rails.logger).to receive(:warn)

    expect { described_class.perform_now }.not_to raise_error
    expect(Rails.logger).to have_received(:warn).with(a_string_including("branch_cleanup"))
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "prunes chat workspaces idle past the retention window" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    chat = ChatSession.create!(user: Factories.user, last_message_at: (described_class::RETAIN_CHAT_WORKSPACES + 1.day).ago)
    path = ChatWorkspace.ensure_root!(chat)
    chat.update_columns(last_message_at: (described_class::RETAIN_CHAT_WORKSPACES + 1.day).ago,
                        updated_at: (described_class::RETAIN_CHAT_WORKSPACES + 1.day).ago)

    described_class.perform_now

    expect(path).not_to exist
    expect(chat.reload.workspace_path).to be_nil
  end

  it "reclaims idle coding checkouts and enforces the coding byte budget" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    repository = Factories.repository
    paths = [ ChatWorkspace::RECLAIM_IDLE_CODING_AFTER + 1.minute, 2.hours, 1.hour ].map do |age|
      chat = ChatSession.create!(user: repository.user, repository: repository)
      chat.update_columns(coding_checkout_branch: "feature", workspace_path: ChatWorkspace.path_for(chat).to_s, last_message_at: age.ago)
      ChatWorkspace.repo_path_for(chat, repository).tap { |path| FileUtils.mkdir_p(path.join(".git")) }
    end
    idle, older, newest = paths
    # Model the disk and remote backup boundaries without pushing a real branch.
    allow(ChatWorkspace).to receive(:du_bytes).and_return(10.megabytes)
    allow_any_instance_of(ChatWorkspace).to receive(:backup_coding_checkout!).and_return("feature")
    AppSetting.current.update!(chat_coding_workspace_budget_mb: 40)

    described_class.perform_now

    expect(idle).not_to exist
    expect(older).to exist
    expect(newest).to exist

    AppSetting.current.update!(chat_coding_workspace_budget_mb: 15)
    described_class.perform_now

    expect(older).not_to exist
    expect(newest).to exist
  end

  it "instruments the chat workspace sweep as a performance phase with item counts" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    allow(ChatWorkspace).to receive(:reclaim_idle_coding_checkouts!).and_return(2048)
    allow(ChatWorkspace).to receive(:reclaim_coding_over_budget!).and_return(4096)

    captured_metadata = nil
    phase_names = []
    allow(PerformanceLogging).to receive(:phase) do |name, metadata, &block|
      phase_names << name
      result = block.call
      captured_metadata = metadata if name == "chat_workspace.sweep"
      result
    end

    described_class.perform_now

    expect(phase_names).to include(
      "chat_workspace.sweep",
      "chat_workspace.prune_idle",
      "chat_workspace.reclaim_idle_coding_checkouts",
      "chat_workspace.reclaim_coding_over_budget",
      "chat_workspace.sweep_orphans"
    )
    expect(captured_metadata).to include(
      idle_coding_bytes_freed: 2048,
      over_budget_bytes_freed: 4096
    )
  end

  it "removes orphaned chat workspace and agent home directories whose ChatSession is gone" do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
    root = Pathname.new(data_root)
    orphan_workspace = root.join("chat-workspaces", "424242")
    orphan_home = root.join("agent_homes", "chats", "424242")
    live_chat = ChatSession.create!(user: Factories.user)
    live_workspace = root.join("chat-workspaces", live_chat.id.to_s)
    live_home = root.join("agent_homes", "chats", live_chat.id.to_s)
    [ orphan_workspace, orphan_home, live_workspace, live_home ].each { |path| FileUtils.mkdir_p(path.to_s) }

    described_class.perform_now

    expect(orphan_workspace).not_to exist
    expect(orphan_home).not_to exist
    expect(live_workspace).to exist
    expect(live_home).to exist
  end

  describe "per-worker filesystem fan-out" do
    include ActiveJob::TestHelper

    def live_worker_queue!(queue_name, hostname:)
      ensure_solid_queue_test_tables!
      SolidQueue::Process.create!(
        hostname: hostname,
        kind: "worker",
        last_heartbeat_at: Time.current,
        metadata: { "queues" => [ queue_name, "runs" ] },
        name: "#{hostname}:1",
        pid: 123,
        created_at: Time.current
      )
    end

    it "fans the local filesystem sweep out to each live storage resume queue" do
      live_worker_queue!("resume-storage-a", hostname: "worker-a")
      live_worker_queue!("resume-storage-b", hostname: "worker-b")
      clear_enqueued_jobs

      described_class.new.perform

      enqueued = enqueued_jobs.select { |j| j["job_class"] == "WorkflowWorkspacePruneJob" }
      expect(enqueued.map { |j| j["queue_name"] }).to contain_exactly("resume-storage-a", "resume-storage-b")
      expect(enqueued.map { |j| j["arguments"] }).to all(eq(["filesystem"]))
    end

    it "sweeps the local disk directly when no worker pods are tracked" do
      clear_enqueued_jobs
      orphan = Pathname.new(data_root).join("workflows", "99999999")
      FileUtils.mkdir_p(orphan)

      described_class.perform_now

      expect(orphan).not_to exist

      expect(enqueued_jobs.select { |j| j["job_class"] == "WorkflowWorkspacePruneJob" }).to be_empty
    end

    it "runs only the local filesystem sweep in the per-worker (filesystem) leg" do
      orphan = Pathname.new(data_root).join("workflows", "99999999")
      FileUtils.mkdir_p(orphan)
      expired = make_workflow(state: "failed", finished_at: (described_class::RETAIN_AFTER_FAILURE + 1.day).ago)

      described_class.perform_now("filesystem")

      expect(orphan).not_to exist
      expect(expired.reload.cleaned_up_at).to be_nil
    end
  end
end
