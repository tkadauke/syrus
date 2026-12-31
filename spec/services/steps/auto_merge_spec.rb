require "rails_helper"
require "ostruct"

RSpec.describe Steps::AutoMerge, :ci_only do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let_it_be(:job) { Factories.job(user: user, repository: repository, pr_number: 7, branch_name: "syrus/issue-42-1") }
  let(:workflow) { Workflows::AutoMerge.instantiate(job: job) }
  let(:step) { workflow.steps.last }
  let(:run) { Factories.run(job: job, step: step, trigger_kind: "auto_merge") }
  let(:client) { GithubClient.new(user: job.user, repository: repository, access_token: "token") }

  def pr(state: "open", mergeable_state: "clean", mergeable: true, head_sha: "abc", base_ref: "main", base_sha: "base")
    OpenStruct.new(
      state: state,
      mergeable: mergeable,
      mergeable_state: mergeable_state,
      labels: [],
      head: OpenStruct.new(sha: head_sha),
      base: OpenStruct.new(ref: base_ref, sha: base_sha)
    )
  end

  def review(commit_id: "abc")
    OpenStruct.new(
      state: "APPROVED",
      commit_id: commit_id,
      author_association: "MEMBER",
      user: OpenStruct.new(login: "reviewer")
    )
  end

  before do
    job.mark_implemented! if job.may_mark_implemented?
    job.save!

    workflow.start!
    workflow.save!
    step.start!
    step.save!
    run.start!
    run.save!

    allow(GithubClient).to receive(:for).and_call_original
    allow(GithubClient).to receive(:for).with(hash_including(repository: repository)).and_return(client)
    allow(client).to receive(:pull_request).and_return(pr)
    allow(client).to receive(:pr_reviews).and_return([ review ])
    allow(client).to receive(:pr_issue_comments).and_return([])
    allow(client).to receive(:pr_commits).and_return([])
    allow(client).to receive(:branch_head_sha).and_return("base")
    allow(client).to receive(:delete_branch).and_return(true)
    # The mergeability preflight records the base the landing graders ran on;
    # the merge step refuses to merge without it (NY10).
    job.update_columns(mergeability_base_sha: "base")
  end

  def octokit_error(error_class, status:, message:)
    error_class.new(status: status, body: { message: message })
  end

  it "re-verifies gates, merges via GitHub, comments, and closes the Job" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 7, hash_including(merge_method: "rebase", sha: "abc"))
    expect(client).to have_received(:add_issue_comment).with("acme/widgets", 7, include(job.slug))
    # The close is the Workflow's final act, applied when it finishes.
    expect(job.reload).to be_landing
    expect(workflow.reload.pending_job_closures_by_id).to eq(job.id => "pr_merged")
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_merged")
  end

  describe "merge lock" do
    let(:unit) { attach_work_unit(workflow, state: "running") }
    let(:key) { "merge:repository:#{repository.id}" }

    before do
      Steps::MergeLockControl.merge_lock_wait = 0
      Steps::MergeLockControl.merge_lock_poll = 0
      job.approve!(via: "github_review")
      job.start_landing!
      job.save!
      unit
    end

    after do
      Steps::MergeLockControl.merge_lock_wait = nil
      Steps::MergeLockControl.merge_lock_poll = nil
    end

    it "releases the lock after a successful merge" do
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
      allow(client).to receive(:add_issue_comment)

      described_class.new(run).call

      expect(unit.work_unit_locks.where(lock_key: key).count).to eq(1)
      expect(unit.work_unit_locks.active.where(lock_key: key)).to be_empty
    end

    it "releases the lock after a failed merge" do
      allow(client).to receive(:merge_pull_request)
        .and_raise(octokit_error(Octokit::UnprocessableEntity, status: 422, message: "Validation Failed"))

      expect { described_class.new(run).call }.to raise_error(Steps::Base::StepFailed)

      expect(unit.work_unit_locks.active.where(lock_key: key)).to be_empty
    end

    it "waits for the holder and then takes the base-moved path once the first landing has merged" do
      other_job = Factories.job(user: user, repository: repository, pr_number: 8, branch_name: "syrus/issue-43-1")
      other_workflow = Workflows::AutoMerge.instantiate(job: other_job)
      other_lock = attach_work_unit(other_workflow, state: "running").work_unit_locks.create!(lock_key: key)
      Steps::MergeLockControl.merge_lock_wait = 30
      Steps::MergeLockControl.merge_lock_poll = 0.001
      job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
      # The first landing merges while this one waits, so the branch head moves.
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("base-after-first-merge")
      allow(client).to receive(:merge_pull_request)
      step_handler = described_class.new(run)
      allow(step_handler).to receive(:sleep) { other_lock.release! }

      step_handler.call

      expect(other_lock.reload.released_at).to be_present
      expect(client).not_to have_received(:merge_pull_request)
      expect(workflow.reload.artifact("landing_base_moved")).to include(
        "validated_base_sha" => "validated-base",
        "current_base_sha" => "base-after-first-merge"
      )
      expect(unit.work_unit_locks.active.where(lock_key: key)).to be_empty
    end

    it "defers without merging while another landing holds the lock" do
      other_job = Factories.job(user: user, repository: repository, pr_number: 8, branch_name: "syrus/issue-43-1")
      other_workflow = Workflows::AutoMerge.instantiate(job: other_job)
      other_unit = attach_work_unit(other_workflow, state: "running")
      other_unit.work_unit_locks.create!(lock_key: key)
      allow(client).to receive(:merge_pull_request)

      described_class.new(run).call

      expect(client).not_to have_received(:merge_pull_request)
      expect(job.reload).to be_approved
      expect(unit.work_unit_locks.active.where(lock_key: key)).to be_empty
    end

    # Regression: the step's own cancel cascaded to the Workflow first, with
    # no cause, so the deferral's attributed cancel found it already cancelled
    # and every deferred landing was recorded as an unattributed cancellation.
    it "records the deferral as the cause of the Workflow's cancellation" do
      other_job = Factories.job(user: user, repository: repository, pr_number: 8, branch_name: "syrus/issue-43-1")
      other_workflow = Workflows::AutoMerge.instantiate(job: other_job)
      attach_work_unit(other_workflow, state: "running").work_unit_locks.create!(lock_key: key)
      allow(client).to receive(:merge_pull_request)

      described_class.new(run).call

      expect(workflow.reload).to be_cancelled
      expect(run.reload).to be_cancelled
      expect(step.reload).to be_cancelled
      expect(workflow.artifact("cancelled_reason")).to eq("landing_deferred")
      expect(workflow.artifact("cancellation")).to include("reason" => "landing_deferred")
      expect(workflow.artifact("cancellation")["kind"]).not_to eq(Workflows::CancellationAttribution::UNATTRIBUTED_KIND)
    end
  end

  # The gate passed, then several seconds of settling/mirroring/parity work
  # followed before the irreversible merge call, and nothing looked again.
  # Stop Landing (or a Job closure) cancelling the Run in that window still
  # merged the PR. formal/SyrusModel/MergeFence.lean.
  it "does not merge when the landing was stopped after the gate passed" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)
    handler = described_class.new(run)
    allow(handler).to receive(:mirror_durable_approval_to_github!) do
      run.update_columns(state: "cancelled", finished_at: Time.current)
      workflow.update_columns(state: "cancelled", finished_at: Time.current)
    end

    expect { handler.call }.to raise_error(Steps::Base::RunEndedExternally)
    expect(client).not_to have_received(:merge_pull_request)
  end

  it "refuses to merge a head SHA whose validation is inconclusive and names the reason", :real_landing_validation_gate do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    stale = Workflow.create!(job: job, trigger_kind: "initial")
    stale.set_artifact!(
      LandingValidationManifest::ARTIFACT_KEY,
      "head_sha" => "abc",
      "targets" => [ { "name" => "rspec", "required" => true, "outcome" => "inconclusive", "reason" => "missing_exit_status" } ]
    )
    allow(client).to receive(:merge_pull_request)

    expect { described_class.new(run).call }.to raise_error(Steps::Base::StepFailed, /rspec was inconclusive \(missing_exit_status\)/)

    expect(client).not_to have_received(:merge_pull_request)
  end

  it "merges when SHA-bound validation for the head is conclusive", :real_landing_validation_gate do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    Workflow.create!(job: job, trigger_kind: "auto_merge").set_artifact!(
      LandingValidationManifest::ARTIFACT_KEY,
      "head_sha" => "abc",
      "targets" => [ { "name" => "rspec", "required" => true, "outcome" => "passed", "has_evidence" => true } ]
    )
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
    apply_pending_job_closures!
    expect(job.reload).to be_closed
  end

  it "stores the merge commit SHA as landed_sha when GitHub returns one" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "abc123def456"))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(job.reload.landed_sha).to eq("abc123def456")
  end

  it "leaves landed_sha nil when the merge response omits a SHA" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(job.reload.landed_sha).to be_nil
  end

  describe "landed commit capture" do
    before do
      job.approve!(via: "github_review")
      job.start_landing!
      job.save!
      job.update_columns(mergeability_base_sha: "base-before-merge")
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: "tip-sha"))
      allow(client).to receive(:add_issue_comment)
    end

    it "captures the base tip SHA before merging and records one LandedCommit row for a single-commit PR" do
      base = "base-before-merge"
      observed_base = nil
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main") { observed_base = base }
      allow(client).to receive(:merge_pull_request) do
        expect(observed_base).to eq("base-before-merge")
        base = "tip-sha"
        OpenStruct.new(merged: true, sha: base)
      end
      stub_repository_history(repository, base: "base-before-merge", head: "tip-sha", resolve_refs: false,
        commits: [ { sha: "tip-sha", message: "Implement feature", date: "2026-08-27T12:00:00Z" } ],
        merge_base_sha: "base-before-merge")

      described_class.new(run).call

      expect(job.reload.landed_sha).to eq("tip-sha")
      rows = LandedCommit.where(landable: job).order(:position)
      expect(rows.pluck(:sha, :kind, :position)).to eq([
        [ "tip-sha", "implementation", 0 ]
      ])
    end

    it "records every commit (including a grader autofix commit) in landing order for a multi-commit PR" do
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("base-before-merge")
      # RepositoryContent#history returns commits newest-first (see the
      # git_mirror and github_host content_provider specs); the tip commit
      # is first, the earliest commit on the branch is last.
      stub_repository_history(repository, base: "base-before-merge", head: "tip-sha", resolve_refs: false,
        commits: [
          { sha: "tip-sha", message: "Implement feature", date: "2026-08-27T12:02:00Z" },
          { sha: "autofix-sha", message: "Autofix: rubocop", date: "2026-08-27T12:01:00Z" },
          { sha: "first-sha", message: "Initial implementation", date: "2026-08-27T12:00:00Z" }
        ],
        merge_base_sha: "base-before-merge")

      described_class.new(run).call

      rows = LandedCommit.where(landable: job).order(:position)
      expect(rows.pluck(:sha, :position)).to eq([
        [ "first-sha", 0 ],
        [ "autofix-sha", 1 ],
        [ "tip-sha", 2 ]
      ])
      expect(rows.pluck(:kind).uniq).to eq([ "implementation" ])
      expect(rows.pluck(:landable_type).uniq).to eq([ "Job" ])
    end

    it "does not fail the landing when repository content is unavailable" do
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("base-before-merge")
      stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("rate limited"))

      expect { described_class.new(run).call }.not_to raise_error
      expect(LandedCommit.where(landable: job)).to be_empty
      apply_pending_job_closures!
      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("pr_merged")
    end

    it "does not record a truncated commit history as complete landing evidence" do
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("base-before-merge")
      stub_repository_history(repository, base: "base-before-merge", head: "tip-sha", resolve_refs: false,
        commits: [ { sha: "tip-sha", message: "Partial", date: "2026-08-27T12:00:00Z" } ],
        merge_base_sha: "base-before-merge", truncated: true)

      expect { described_class.new(run).call }.not_to raise_error
      expect(LandedCommit.where(landable: job)).to be_empty
    end

    it "does not fail the landing when the history has no commits" do
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("base-before-merge")
      stub_repository_history(repository, base: "base-before-merge", head: "tip-sha", resolve_refs: false, commits: [])

      expect { described_class.new(run).call }.not_to raise_error
      expect(LandedCommit.where(landable: job)).to be_empty
      apply_pending_job_closures!
      expect(job.reload).to be_closed
    end
  end

  it "cancels the run and workflow when the PR was already closed" do
    allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
    allow(client).to receive(:pull_request).and_return(pr(state: "closed"))

    described_class.new(run).call

    expect(run.reload).to be_cancelled
    expect(step.reload).to be_cancelled
    expect(workflow.reload).to be_cancelled
  end

  it "closes the Job when the PR was already closed externally so the landing queue isn't blocked" do
    # Job 340 regression: when the gate evaluated to :closed, the
    # old code cancelled the workflow without transitioning the Job
    # out of :landing, leaving the repository permanently occupied
    # in the landing queue.
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
    allow(client).to receive(:pull_request).and_return(pr(state: "closed"))

    described_class.new(run).call

    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_closed")
  end

  it "defers landing back to :approved (preserving approval) AND dispatches a Rebase workflow inline when the gate is :needs_rebase" do
    job.approve!(via: "github_review")
    original_approved_at = job.approved_at
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(
      pr(mergeable_state: "behind", base_ref: "syrus/parent", base_sha: "parent-sha")
    )
    allow(WorkUnits::Launcher).to receive(:start!)

    expect {
      described_class.new(run).call
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

    expect(job.reload).to be_approved
    rebase = job.workflows.where(trigger_kind: "rebase").last
    expect(rebase.artifact("rebase_base_branch")).to eq("syrus/parent")
    expect(rebase.artifact("rebase_base_sha")).to eq("parent-sha")
    # Approval persists across the defer — operator doesn't have to re-approve.
    expect(job.approved_at).to eq(original_approved_at)
    expect(job.approved_via).to eq("github_review")
    expect(WorkUnits::Launcher).to have_received(:start!).with(an_instance_of(Workflow))
  end

  it "does not dispatch a second Rebase workflow when one is already active" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    existing = Workflows::Rebase.instantiate(job: job)
    existing.update!(state: "running")
    attach_work_unit(existing)
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "behind"))
    allow(WorkUnits::Launcher).to receive(:start!)

    expect {
      described_class.new(run).call
    }.not_to change { job.workflows.where(trigger_kind: "rebase").count }

    expect(WorkUnits::Launcher).not_to have_received(:start!)
  end

  it "does not dispatch another Rebase workflow when the latest no-op rebase already covered this head/base" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    rebase = Workflows::Rebase.instantiate(job: job)
    rebase.update!(
      state: "succeeded",
      artifacts: {
        "auto_rebase_result" => {
          "reason" => "rebased",
          "changed" => false,
          "post_sha" => "abc",
          "base_sha" => "base"
        }
      }
    )
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "behind", mergeable: false))
    allow(WorkUnits::Launcher).to receive(:start!)

    expect {
      described_class.new(run).call
    }.not_to change { job.workflows.where(trigger_kind: "rebase").count }

    expect(job.reload).to be_approved
    expect(job.pr_mergeable).to be false
    expect(run.reload).to be_cancelled
    expect(WorkUnits::Launcher).not_to have_received(:start!)
  end

  it "dispatches a fresh Rebase workflow when GitHub's PR base sha is stale after a no-op rebase" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    Workflows::Rebase.instantiate(job: job).update!(
      state: "succeeded",
      artifacts: {
        "auto_rebase_result" => {
          "reason" => "rebased",
          "changed" => false,
          "post_sha" => "abc",
          "base_sha" => "old-base"
        }
      }
    )
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "dirty", mergeable: false, base_sha: "old-base"))
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("new-live-base")
    allow(WorkUnits::Launcher).to receive(:start!)

    expect {
      described_class.new(run).call
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

    expect(WorkUnits::Launcher).to have_received(:start!).with(an_instance_of(Workflow))
  end

  it "fails landing instead of dispatching a rebase once REBASE_ATTEMPT_CAP consecutive rebases have failed" do
    job.approve!(via: "github_review")
    PollRebaseJob::REBASE_ATTEMPT_CAP.times do
      workflow = Workflows::Rebase.instantiate(job: job)
      workflow.steps.find_by!(kind: "agent_rebase").update!(state: "failed")
      workflow.update!(state: "failed")
    end
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "dirty"))

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem&.code.to_s).to eq("rebase_cap_reached")
    }
  end

  it "defers landing when the gate is :transient so the landing queue can advance" do
    job.approve!(via: "github_review")
    original_approved_at = job.approved_at
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "unknown"))

    described_class.new(run).call

    expect(job.reload).to be_approved
    expect(job.approved_at).to eq(original_approved_at)
  end

  it "waits out a transient 'unknown' (GitHub recomputing after our push) and merges once it settles to clean" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    # First check is "unknown" (GitHub still recomputing after the
    # push step); a beat later it resolves to "clean".
    allow(client).to receive(:pull_request).and_return(
      pr(mergeable_state: "unknown"),
      pr(mergeable_state: "clean")
    )
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 7, hash_including(merge_method: "rebase", sha: "abc"))
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_merged")
  end

  it "gives up and defers only after the settle budget is exhausted" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "unknown"))
    allow(client).to receive(:merge_pull_request)

    described_class.new(run).call

    # Initial evaluation + MERGEABILITY_SETTLE_ATTEMPTS retries.
    expect(client).to have_received(:pull_request)
      .at_least(described_class::MERGEABILITY_SETTLE_ATTEMPTS + 1).times
    expect(client).not_to have_received(:merge_pull_request)
    expect(job.reload).to be_approved
  end

  it "queues the merge attempt while a stack parent is still open" do
    parent = Factories.job(user: user, repository: repository, issue_number: 41, pr_number: 6)
    job.update!(parent_job: parent)
    allow(client).to receive(:merge_pull_request)

    described_class.new(run).call

    expect(client).not_to have_received(:merge_pull_request)
    expect(workflow.reload.artifact("pending_auto_merge")).to eq("waiting_for_parent")
    expect(run.reload).to be_cancelled
    expect(run.job_logs.find { |log| log.chunk.include?("waiting for parent #{parent.slug} to merge") }.kind).to eq("system")
  end

  {
    "unknown" => "deferred - mergeable_state=unknown",
    "has_hooks" => "deferred - mergeable_state=has_hooks",
    "behind" => "deferred - mergeable_state=behind",
    "dirty" => "deferred - mergeable_state=dirty"
  }.each do |mergeable_state, log_message|
    it "cancels cleanly when mergeable_state is #{mergeable_state.inspect}" do
      allow(client).to receive(:pull_request).and_return(pr(mergeable_state: mergeable_state))
      allow(client).to receive(:merge_pull_request)
      allow(WorkUnits::Launcher).to receive(:start!)

      expect { described_class.new(run).call }.not_to raise_error

      expect(client).not_to have_received(:merge_pull_request)
      expect(run.reload).to be_cancelled
      expect(step.reload).to be_cancelled
      expect(workflow.reload).to be_cancelled
      expect(job.reload.failure_count).to eq(0)
      expect(run.job_logs.pluck(:chunk)).to include(include(log_message))
    end
  end

  {
    "blocked" => "PR mergeable_state is \"blocked\""
  }.each do |mergeable_state, error_message|
    it "raises StepFailed when mergeable_state is #{mergeable_state.inspect}" do
      allow(client).to receive(:pull_request).and_return(pr(mergeable_state: mergeable_state))

      expect {
        described_class.new(run).call
      }.to raise_error(Steps::Base::StepFailed, /#{Regexp.escape(error_message)}/)

      expect(run.reload).to be_running
      expect(step.reload).to be_running
      expect(workflow.reload).to be_running
    end
  end

  it "mirrors durable Syrus approval to GitHub for the current head before merging" do
    job.approve!(via: "operator", by_user: user)
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "clean", head_sha: "current-head"))
    allow(client).to receive(:pr_reviews).and_return([ OpenStruct.new(state: "APPROVED", commit_id: "old-head") ])
    allow(Job::ApprovalPropagator).to receive(:approve).and_return(Job::ApprovalPropagator::Result.new(message: "GitHub review left.", status: :success))
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(Job::ApprovalPropagator).to have_received(:approve).with(job, user: user)
    expect(client).to have_received(:merge_pull_request)
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(run.job_logs.pluck(:chunk)).to include(include("mirrored Syrus approval to GitHub"))
  end

  it "does not mirror durable Syrus approval when GitHub already approved the current head" do
    job.approve!(via: "operator", by_user: user)
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "clean", head_sha: "current-head"))
    allow(client).to receive(:pr_reviews).and_return([ OpenStruct.new(state: "APPROVED", commit_id: "current-head") ])
    allow(Job::ApprovalPropagator).to receive(:approve)
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(Job::ApprovalPropagator).not_to have_received(:approve)
    expect(client).to have_received(:merge_pull_request)
  end

  # Regression: production hit "auto_merge: PR mergeable_state is
  # \"unstable\"" → fail_landing wiped the approval. `unstable`
  # means a non-required CI check is failing but the merge call
  # itself would succeed. AutoMergeGate now treats it as :ready;
  # if GitHub actually refuses the merge, the existing
  # TRANSIENT_MERGE_ERRORS path catches it and defers (approval
  # preserved).
  it "attempts the merge when mergeable_state is \"unstable\"" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:pull_request).and_return(pr(mergeable_state: "unstable"))
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_merged")
  end

  it "defers and requeues landing when the base branch moved after validation" do
    job.approve!(via: "github_review")
    job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
    job.start_landing!
    job.save!
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base")
    allow(client).to receive(:merge_pull_request)

    freeze_time do
      expect {
        described_class.new(run).call
      }.to have_enqueued_job(LandingQueueProcessorJob)
        .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
    end

    expect(client).not_to have_received(:merge_pull_request)
    expect(job.reload).to be_approved
    expect(workflow.reload).to be_cancelled
    expect(workflow.artifact("landing_base_moved")).to include(
      "validated_base_sha" => "validated-base",
      "current_base_sha" => "current-base",
      "base_ref" => "main"
    )
  end

  # Regression (formal/SyrusModel/LandingBase.lean): a base that could not be
  # read used to count as unchanged, so GitHub's rebase merge could land
  # commits onto a base no grader ran on.
  # NY10 (A): with no recorded validated base nothing proves which base the
  # graders ran on, so the merge waits for a preflight to record one.
  it "defers instead of merging when no validated base was recorded" do
    job.approve!(via: "github_review")
    job.update_columns(mergeability_base_sha: nil)
    job.start_landing!
    job.save!
    allow(client).to receive(:merge_pull_request)

    freeze_time do
      expect {
        described_class.new(run).call
      }.to have_enqueued_job(LandingQueueProcessorJob)
        .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
    end

    expect(client).not_to have_received(:merge_pull_request)
    expect(job.reload).to be_approved
    expect(workflow.reload.artifact("landing_base_moved")).to include("reason" => "validated_base_not_recorded")
  end

  {
    "GitHub errors" => -> { raise Octokit::ServiceUnavailable },
    "GitHub returns no SHA" => -> { nil }
  }.each do |description, read_base|
    it "defers instead of merging when #{description} reading the base before the merge" do
      job.approve!(via: "github_review")
      job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
      job.start_landing!
      job.save!
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main") { read_base.call }
      allow(client).to receive(:merge_pull_request)

      freeze_time do
        expect {
          described_class.new(run).call
        }.to have_enqueued_job(LandingQueueProcessorJob)
          .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
      end

      expect(client).not_to have_received(:merge_pull_request)
      expect(job.reload).to be_approved
      expect(workflow.reload).to be_cancelled
      expect(workflow.artifact("landing_base_moved")).to include(
        "validated_base_sha" => "validated-base",
        "current_base_sha" => nil,
        "reason" => "base_unverified_before_merge"
      )
    end
  end

  describe "a base that moved after validation under trusted clean rebases" do
    let(:handler) { described_class.new(run) }
    # A grade older than LandingValidationCache::MAX_AGE cannot carry across
    # the rebase, which is what sends these examples down the re-grade path.
    let(:validation_checked_at) { (LandingValidationCache::MAX_AGE + 1.day).ago.iso8601 }

    before do
      job.repository.update!(trust_clean_rebase_grade: true)
      job.approve!(via: "github_review")
      job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
      job.start_landing!
      job.save!
      workflow.set_artifact!(
        LandingValidationCache::ARTIFACT_KEY,
        {
          "required_graders_passed" => true,
          "head_sha" => "old-head",
          "base_sha" => "validated-base",
          "base_ref" => "main",
          "grader_fingerprint" => "grader-fp",
          "changed_files_fingerprint" => "files-fp",
          "validation_source" => "graders",
          "checked_at" => validation_checked_at
        }
      )
      rebase_result = AutoRebase::Result.new(
        true,
        "rebased",
        "advanced abc1234 → def5678",
        changed: true,
        pre_sha: "old-head",
        post_sha: "new-head",
        base_sha: "current-base"
      )
      allow(AutoRebase).to receive(:new).and_return(instance_double(AutoRebase, call: rebase_result))
      allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base")
      stub_repository_tree_sha("new-head", "new-tree")
      stub_repository_tree_sha("current-base", "current-base-tree")
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
      allow(client).to receive(:add_issue_comment)
      # The workflow checkout move is git against a real clone; the decision
      # to make it is what these examples pin.
      allow(handler).to receive(:sync_workspace_to_rebased_head!).and_return(true)
    end

    # Regression: with trust_clean_rebase_grade on, a clean rebase onto a
    # moved base still threw a current grade away and re-graded, so every solo
    # landing another landing beat to the merge graded again from scratch.
    context "with a grade that carries" do
      let(:validation_checked_at) { Time.current.iso8601 }

      it "merges the rebased head on the carried grade without re-grading" do
        handler.call

        expect(client).to have_received(:merge_pull_request).with("acme/widgets", anything, hash_including(sha: "new-head"))
        expect(handler).not_to have_received(:sync_workspace_to_rebased_head!)
        expect(step.reload.details[Steps::AutoMergeControl::BASE_MOVE_REBASE_DETAIL]).to include(
          "validated_base_sha" => "validated-base", "base_sha" => "current-base", "carried" => true
        )
        expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
          "head_sha" => "new-head", "base_sha" => "current-base", "validation_source" => "final_clean_rebase"
        )
      end
    end

    it "re-grades the rebased head when its grade cannot carry" do
      expect { handler.call }.to raise_error(Steps::AutoMergeControl::BaseMovedRegrade)

      expect(client).not_to have_received(:merge_pull_request)
      expect(handler).to have_received(:sync_workspace_to_rebased_head!)
        .with(branch: "syrus/issue-42-1", base_ref: "main", post_sha: "new-head", context: "auto_merge")
      expect(step.reload.details).to include(
        "failure_code" => Steps::AutoMergeControl::BaseMovedRegrade::FAILURE_CODE,
        Steps::AutoMergeControl::BASE_MOVE_REBASE_DETAIL => include(
          "validated_base_sha" => "validated-base",
          "base_sha" => "current-base",
          "post_sha" => "new-head",
          "carried" => false
        )
      )
      expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
        "head_sha" => "old-head", "base_sha" => "validated-base", "validation_source" => "graders"
      )
      # The next merge step merges the head GitHub reports after the re-grade,
      # not the rebase's head.
      expect(workflow.artifact("landing_base_moved_rebase")).to be_nil
      expect(workflow.artifact("landing_base_moved_regrade")).to include("post_sha" => "new-head")
      expect(job.reload).to have_attributes(mergeability_base_sha: "current-base", mergeability_head_sha: "new-head")
    end

    it "routes the failure into the Workflow's re-grade branch" do
      expect { handler.call }.to raise_error(Steps::AutoMergeControl::BaseMovedRegrade)

      existing = workflow.steps.order(:position).pluck(:id, :kind)
      StepDispatcher.fail_from(step.reload)

      chain = workflow.reload.steps.order(:position).pluck(:id, :kind)
      expect(chain.take(existing.size)).to eq(existing)
      expect(chain.drop(existing.size).map(&:last)).to eq(%w[ grader_fanout grader_collect push auto_merge ])
      expect(workflow).not_to be_failed
    end

    it "defers instead of merging when no re-grade branch is left" do
      step.update!(details: step.details.except("try_id"))

      freeze_time do
        expect { handler.call }.to have_enqueued_job(LandingQueueProcessorJob)
          .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
      end

      expect(client).not_to have_received(:merge_pull_request)
      expect(handler).not_to have_received(:sync_workspace_to_rebased_head!)
      expect(job.reload).to be_approved
      expect(workflow.reload).to be_cancelled
    end

    it "defers instead of merging when the workflow checkout cannot be moved to the rebased head" do
      allow(handler).to receive(:sync_workspace_to_rebased_head!).and_return(false)

      freeze_time do
        expect { handler.call }.to have_enqueued_job(LandingQueueProcessorJob)
          .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
      end

      expect(client).not_to have_received(:merge_pull_request)
      expect(job.reload).to be_approved
      expect(workflow.reload).to be_cancelled
      expect(step.reload.details).not_to include("failure_code")
    end
  end

  it "merges the rebased head when a clean rebase onto a moved base keeps the graded base" do
    job.repository.update!(trust_clean_rebase_grade: true)
    job.approve!(via: "github_review")
    job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
    job.start_landing!
    job.save!
    workflow.set_artifact!(
      LandingValidationCache::ARTIFACT_KEY,
      {
        "required_graders_passed" => true,
        "head_sha" => "old-head",
        "base_sha" => "validated-base",
        "base_tree_sha" => "same-base-tree",
        "base_ref" => "main",
        "grader_fingerprint" => "grader-fp",
        "changed_files_fingerprint" => "files-fp",
        "checked_at" => Time.current.iso8601
      }
    )
    rebase_result = AutoRebase::Result.new(
      true,
      "rebased",
      "advanced abc1234 → def5678",
      changed: true,
      pre_sha: "old-head",
      post_sha: "new-head",
      base_sha: "current-base"
    )
    allow(AutoRebase).to receive(:new).and_return(instance_double(AutoRebase, call: rebase_result))
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base", "current-base")
    stub_repository_tree_sha("new-head", "new-tree")
    stub_repository_tree_sha("current-base", "same-base-tree")
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:add_issue_comment)
    described_class.new(run).call

    # Regression: the parity check read the head from the PR fetched before
    # the rebase and refused the merge as unproven for the stale head.
    expect(LandingValidationManifest).to have_received(:gate).with(hash_including(sha: "new-head"))
    expect(LandingValidationManifest).not_to have_received(:gate).with(hash_including(sha: "old-head"))
    expect(AutoRebase).to have_received(:new).with(job, base_branch: "main", branch_name: "syrus/issue-42-1")
    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 7, hash_including(merge_method: "rebase", sha: "new-head"))
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(workflow.reload).to be_running
    expect(workflow.artifact("landing_base_moved_rebase")).to include(
      "succeeded" => true,
      "post_sha" => "new-head",
      "base_sha" => "current-base"
    )
    expect(workflow.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "head_sha" => "new-head",
      "base_sha" => "current-base",
      "validation_source" => "final_clean_rebase"
    )
  end

  def start_landing!
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
  end

  # The merge is refused; the PR re-read afterwards is `after_refusal`.
  def refuse_merge_with(error, after_refusal:)
    allow(client).to receive(:merge_pull_request) do
      allow(client).to receive(:pull_request).and_return(after_refusal)
      raise error
    end
  end

  def expect_deferred_with(message)
    expect { described_class.new(run).call }.not_to change { job.reload.failure_count }
    expect(job.reload).to be_approved
    expect(workflow.reload).to be_cancelled
    log = run.job_logs.find { |entry| entry.chunk.include?("auto_merge: deferred") }
    expect(log.chunk).to include(message)
  end

  [
    [ Octokit::Conflict, 409, "Pull request head is changing." ],
    [ Octokit::ServiceUnavailable, 503, "GitHub is temporarily unavailable." ],
    [ Octokit::InternalServerError, 500, "GitHub had an internal error." ]
  ].each do |error_class, status, message|
    it "defers cleanly when merge_pull_request raises #{error_class}" do
      start_landing!
      allow(client).to receive(:merge_pull_request)
        .and_raise(octokit_error(error_class, status: status, message: message))

      expect_deferred_with(message)
    end
  end

  [ [ Octokit::MethodNotAllowed, 405 ], [ Octokit::UnprocessableEntity, 422 ] ].each do |error_class, status|
    context "when GitHub refuses the merge with #{status}" do
      it "defers when the PR head moved, whatever the message says" do
        start_landing!
        refuse_merge_with(octokit_error(error_class, status: status, message: "Something unrelated"), after_refusal: pr(head_sha: "moved"))

        expect_deferred_with("Something unrelated")
      end

      it "defers while GitHub is still computing mergeability" do
        start_landing!
        refuse_merge_with(octokit_error(error_class, status: status, message: "nope"), after_refusal: pr(mergeable_state: "unknown"))

        expect_deferred_with("nope")
      end

      it "defers when the PR cannot be re-read" do
        start_landing!
        allow(client).to receive(:merge_pull_request) do
          allow(client).to receive(:pull_request).and_raise(Octokit::ServiceUnavailable)
          raise octokit_error(error_class, status: status, message: "nope")
        end

        expect_deferred_with("nope")
      end

      it "defers when the base moved after validation" do
        start_landing!
        allow(client).to receive(:merge_pull_request) do
          allow(client).to receive(:branch_head_sha).and_return("moved-base")
          raise octokit_error(error_class, status: status, message: "nope")
        end
        handler = described_class.new(run)
        allow(handler).to receive(:rebase_and_continue_after_base_move!).and_return(:deferred)

        expect { handler.call }.not_to raise_error
        expect(handler).to have_received(:rebase_and_continue_after_base_move!)
      end

      it "fails instead of deferring when the PR state is unchanged, even if the message mentions a race" do
        start_landing!
        refuse_merge_with(
          octokit_error(error_class, status: status, message: "Base branch was modified. Review and try the merge again."),
          after_refusal: pr
        )

        expect { described_class.new(run).call }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.cause).to be_a(error_class) }
        expect(run.reload).to be_running
      end
    end
  end

  it "dispatches a rebase workflow when the refused PR reports rebaseable=false" do
    start_landing!
    original_approved_at = job.approved_at
    allow(WorkUnits::Launcher).to receive(:start!)
    unrebaseable = pr
    unrebaseable.rebaseable = false
    refuse_merge_with(octokit_error(Octokit::MethodNotAllowed, status: 405, message: "Merge failed"), after_refusal: unrebaseable)

    expect {
      described_class.new(run).call
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

    expect(job.reload).to be_approved
    expect(job.approved_at).to eq(original_approved_at)
    expect(run.reload).to be_cancelled
    expect(workflow.reload).to be_cancelled
    expect(WorkUnits::Launcher).to have_received(:start!).with(an_instance_of(Workflow))
    expect(run.job_logs.pluck(:chunk)).to include(include("GitHub rejected rebase merge"))
  end

  it "does not treat 'cannot be rebased' text as a rebase rejection when the PR is rebaseable" do
    start_landing!
    refusable = pr
    refusable.rebaseable = true
    refuse_merge_with(octokit_error(Octokit::MethodNotAllowed, status: 405, message: "This branch can't be rebased"), after_refusal: refusable)

    expect { described_class.new(run).call }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.cause).to be_a(Octokit::MethodNotAllowed) }
    expect(job.workflows.where(trigger_kind: "rebase")).to be_empty
  end

  it "raises StepFailed for persistent Octokit merge errors" do
    job.approve!(via: "github_review")
    job.start_landing!
    job.save!
    allow(client).to receive(:merge_pull_request)
      .and_raise(octokit_error(Octokit::Forbidden, status: 403, message: "Branch protection blocked the merge."))

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.cause).to be_a(Octokit::Forbidden) }

    expect(run.reload).to be_running
    expect(workflow.reload).to be_running
  end

  describe "branch deletion after merge" do
    before do
      job.approve!(via: "github_review")
      job.start_landing!
      job.save!
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
      allow(client).to receive(:add_issue_comment)
      allow(client).to receive(:delete_branch).and_return(true)
    end

    it "deletes the branch and stamps branch_deleted_at after a successful merge" do
      described_class.new(run).call

      expect(client).to have_received(:delete_branch).with("acme/widgets", "syrus/issue-42-1")
      expect(job.reload.branch_deleted_at).to be_present
    end

    it "retargets open stacked child PRs onto the merged base before deleting the branch" do
      child = Factories.job(user: user, repository: repository, pr_number: 8, branch_name: "syrus/issue-43-1")
      child.update_columns(parent_job_id: job.id)
      calls = []
      allow(client).to receive(:update_pull_request_base) { |_slug, number, base:| calls << [ :retarget, number, base ] }
      allow(client).to receive(:delete_branch) { |_slug, branch| calls << [ :delete, branch ] }

      described_class.new(run).call

      expect(calls).to eq([ [ :retarget, 8, "main" ], [ :delete, "syrus/issue-42-1" ] ])
    end

    it "does not stamp branch_deleted_at when branch cleanup is left for later" do
      allow(client).to receive(:delete_branch).and_return(false)

      described_class.new(run).call

      apply_pending_job_closures!
      expect(job.reload).to be_closed
      expect(job.branch_deleted_at).to be_nil
    end

    it "does not fail the landed job when the merge comment cleanup fails" do
      allow(client).to receive(:add_issue_comment)
        .and_raise(octokit_error(Octokit::ServerError, status: 504, message: "Gateway Timeout"))

      expect { described_class.new(run).call }.not_to raise_error

      apply_pending_job_closures!
      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("pr_merged")
    end

    it "skips delete_branch when branch_name is absent" do
      job.update!(branch_name: nil)

      described_class.new(run).call

      expect(client).not_to have_received(:delete_branch)
      expect(job.reload.branch_deleted_at).to be_nil
    end
  end
end
