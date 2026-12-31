require "rails_helper"
require "ostruct"

RSpec.describe EmergencyLand::Lander do
  # The first User created in the process is auto-promoted to admin
  # (User#promote_first_user_to_admin) -- consume that slot with a decoy
  # admin first so the other lets are guaranteed non-admin regardless of
  # reference order.
  let_it_be(:decoy_admin) { Factories.user(admin: true) }
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner, owner: "acme", name: "widgets", default_branch: "main") }
  let_it_be(:chat_session) { ChatSession.create!(user: owner, repository: repository, mode: "coding", coding_checkout_branch: "syrus/emergency-1") }
  let_it_be(:job) do
    Factories.job(
      user: owner,
      repository: repository,
      state: "coding",
      linked_chat_id: chat_session.id,
      branch_name: "syrus/emergency-1",
      issue_title: "Fix the incident"
    )
  end
  let(:client) { GithubClient.new(user: owner, access_token: "ghp_test") }

  def stub_ahead_commits(commits: [ { sha: "abc123" } ])
    stub_repository_history(repository, base: "main", head: "syrus/emergency-1", commits: commits, merge_base_sha: "base")
  end

  def stub_open_pr(number: 9)
    allow(client).to receive(:open_pull_request_for_head).and_return(nil)
    allow(client).to receive(:create_pull_request).and_return(OpenStruct.new(number: number))
  end

  def stub_mergeable_pr(number: 9, mergeable: true, head_sha: "headsha123", head_ref: job.branch_name,
    head_repository: repository.slug, base_ref: job.effective_base_branch)
    allow(client).to receive(:pull_request)
      .with("acme/widgets", number, bypass_cache: true)
      .and_return(OpenStruct.new(
        mergeable: mergeable,
        head: OpenStruct.new(sha: head_sha, ref: head_ref, repo: OpenStruct.new(full_name: head_repository)),
        base: OpenStruct.new(ref: base_ref)
      ))
  end

  def stub_mergeability_sequence(*values, number: 9, head_shas: [])
    responses = values.each_with_index.map do |mergeable, index|
      OpenStruct.new(
        mergeable: mergeable,
        head: OpenStruct.new(sha: head_shas[index] || "headsha123", ref: job.branch_name,
          repo: OpenStruct.new(full_name: repository.slug)),
        base: OpenStruct.new(ref: job.effective_base_branch)
      )
    end
    allow(client).to receive(:pull_request)
      .with("acme/widgets", number, bypass_cache: true)
      .and_return(*responses)
  end

  def stub_merge(number: 9, merged: true, sha: "mergedsha123", expected_sha: "headsha123")
    allow(client).to receive(:merge_pull_request)
      .with("acme/widgets", number, hash_including(merge_method: "rebase", sha: expected_sha))
      .and_return(OpenStruct.new(merged: merged, sha: sha))
  end

  before do
    allow(Feature).to receive(:emergency_land_enabled?).and_return(true)
  end

  # NY43: emergency landing takes the per-branch merge lock for its merge, on a
  # short-lived WorkUnit, so it cannot merge between a landing lane's head
  # check and that lane's merge (formal/SyrusModel/MergeExclusion.lean).
  describe "the merge lock" do
    def lane_holding_merge_lock!
      other = Factories.job(user: owner, repository: repository)
      unit = other.reload.workflows.order(:id).last.work_unit
      unit.work_unit_locks.create!(lock_key: WorkDefinitions.merge_lock_key_for(job))
      unit
    end

    before do
      Steps::MergeLockControl.merge_lock_wait = 0
      Steps::MergeLockControl.merge_lock_poll = 0
    end

    after do
      Steps::MergeLockControl.merge_lock_wait = nil
      Steps::MergeLockControl.merge_lock_poll = nil
    end

    it "does not merge while a landing lane holds the merge lock for the branch" do
      lane_holding_merge_lock!
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to include("merge lock")
      expect(client).not_to have_received(:merge_pull_request)
    end

    it "refuses instead of erroring when other work claims the Job's lock before the merge" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)
      allow(WorkUnits::Launcher).to receive(:start_workflowless!)
        .and_raise(WorkUnits::Launcher::LockConflict.new(lock_key: "job:#{job.id}", work_unit: nil))

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to include("acquired active work")
      expect(client).not_to have_received(:merge_pull_request)
    end

    it "holds the merge lock on its own WorkUnit for the merge and releases it after" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      key = WorkDefinitions.merge_lock_key_for(job)
      held_during_merge = nil
      allow(client).to receive(:merge_pull_request) do
        held_during_merge = WorkUnitLock.active.find_by(lock_key: key)&.work_unit&.kind
        OpenStruct.new(merged: true, sha: "mergedsha123")
      end

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_success
      expect(held_during_merge).to eq("emergency_land")
      expect(WorkUnitLock.active.where(lock_key: key)).to be_empty
      expect(WorkUnit.where(kind: "emergency_land").sole).to have_attributes(state: "succeeded")
    end

    it "reports merge completion when merge-lock cleanup fails after GitHub merged" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)
      unit = WorkUnit.new(state: "running")
      allow(unit).to receive(:reload).and_return(unit)
      allow(unit).to receive(:mark_terminal!).and_raise(ActiveRecord::StatementInvalid, "database unavailable")
      lander = described_class.new(job: job, user: owner, client: client)
      allow(lander).to receive(:launch_merge_lock_unit!).and_return(unit)
      allow(lander).to receive(:acquire_merge_lock).and_return(true)

      expect {
        lander.land
      }.to raise_error(EmergencyLand::Lander::MergeCompletedError) do |error|
        expect(error.cause).to be_a(ActiveRecord::StatementInvalid)
      end
      expect(client).to have_received(:merge_pull_request)
    end
  end

  describe "success" do
    it "opens the PR, merges it, and records a distinguishable audit trail" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9, sha: "mergedsha123")
      expect(client).not_to receive(:compare_commits)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_success
      expect(result.pr_number).to eq(9)
      expect(client).to have_received(:create_pull_request)
        .with("acme/widgets", hash_including(base: "main", head: "acme:syrus/emergency-1"))
      expect(client).to have_received(:merge_pull_request)
        .with("acme/widgets", 9, hash_including(merge_method: "rebase", sha: "headsha123"))

      job.reload
      expect(job).to be_closed
      expect(job.pr_number).to eq(9)
      expect(job.landed_sha).to eq("mergedsha123")
      expect(job.closure_reason).to eq("emergency_landed")
      expect(job.emergency_landed_at).to be_present
      expect(job.emergency_landed_by_user_id).to eq(owner.id)
      expect(job.emergency_landed_by_membership_tier).to eq("admin")
      expect(job.emergency_land_source_sha).to eq("headsha123")
      expect(job.emergency_land_skipped_controls).to match_array(described_class::SKIPPED_CONTROLS)
      expect(job.emergency_land_skipped_controls).to include(*%w[graders adversarial_review security_review visual_review admission_control normal_worker_queue])
    end

    it "reuses an already-open PR instead of opening a duplicate" do
      job.update!(pr_number: 4)
      stub_ahead_commits
      stub_mergeable_pr(number: 4)
      stub_merge(number: 4)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_success
      expect(job.reload.pr_number).to eq(4)
    end

    it "refuses a stale PR number whose head does not match the Job branch" do
      job.update!(pr_number: 4)
      stub_ahead_commits
      stub_mergeable_pr(number: 4, head_ref: "unrelated-branch")
      expect(client).not_to receive(:merge_pull_request)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to include("expected main from acme/widgets:syrus/emergency-1")
    end

    it "refuses when the PR head moved after the operator confirmed the landing" do
      job.update!(pr_number: 4)
      stub_ahead_commits
      stub_mergeable_pr(number: 4, head_sha: "b" * 40)
      expect(client).not_to receive(:merge_pull_request)

      result = described_class.land(job: job, user: owner, client: client, expected_sha: "a" * 40)

      expect(result).to be_refused
      expect(result.message).to include("confirmed head moved", "a" * 40, "b" * 40)
      expect(job.reload).to be_coding
    end

    it "refuses a PR whose head repository does not match the Job repository" do
      job.update!(pr_number: 4)
      stub_ahead_commits
      stub_mergeable_pr(number: 4, head_repository: "acme/unrelated")

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to include("acme/unrelated:syrus/emergency-1")
    end

    it "refuses a PR whose base does not match the Job's effective base" do
      job.update!(pr_number: 4)
      stub_ahead_commits
      stub_mergeable_pr(number: 4, base_ref: "release")

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to include("targets release")
    end

    it "retires queued zero-run ownership only after safety validation passes" do
      workflow = Workflow.create!(job:, trigger_kind: "initial", state: "queued")
      unit = WorkUnit.new(workflow:, state: "queued")
      allow(WorkUnits::Ownership).to receive(:active_units_for_job).and_call_original
      allow(WorkUnits::Ownership).to receive(:active_units_for_job).with(job) { unit.active? ? [ unit ] : [] }
      allow(WorkUnits::WorkflowCancellation).to receive(:cancel!)
      allow(unit).to receive(:preempt!) { unit.state = "cancelled" }
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_success
      expect(WorkUnits::WorkflowCancellation).to have_received(:cancel!).with(workflow, hash_including(reason: "emergency_land_superseded"))
      expect(unit).to have_received(:preempt!).with(reason: "emergency_land_superseded")
    end

    it "records global_admin as the confirmer tier for a global admin with no repository membership" do
      global_admin = Factories.user(admin: true)
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)

      result = described_class.land(job: job, user: global_admin, client: client)

      expect(result).to be_success
      expect(job.reload.emergency_landed_by_user_id).to eq(global_admin.id)
      expect(job.reload.emergency_landed_by_membership_tier).to eq("global_admin")
    end

    it "distinguishes an audit failure after GitHub has completed the merge" do
      job.update!(pr_number: 4)
      stub_ahead_commits
      stub_mergeable_pr(number: 4)
      stub_merge(number: 4)
      allow(job).to receive(:update!).and_raise(ActiveRecord::StatementInvalid, "database unavailable")

      expect {
        described_class.land(job: job, user: owner, client: client, expected_sha: "headsha123")
      }.to raise_error(EmergencyLand::Lander::MergeCompletedError) do |error|
        expect(error.cause).to be_a(ActiveRecord::StatementInvalid)
      end
      expect(client).to have_received(:merge_pull_request)
    end
  end

  describe "refusal guard clauses" do
    it "refuses when the feature flag is off" do
      allow(Feature).to receive(:emergency_land_enabled?).and_return(false)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/not enabled/i)
    end

    it "refuses a user who fails the repository admin permission check" do
      outsider = Factories.user

      result = described_class.land(job: job, user: outsider, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/admin permission/i)
    end

    it "refuses a write-tier repository member" do
      writer = Factories.user
      RepositoryMembership.create!(repository: repository, user: writer, role: "write")

      result = described_class.land(job: job, user: writer, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/admin permission/i)
    end

    it "accepts implemented as an eligible branch-backed state and continues validation" do
      job.update!(state: "implemented")

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/no pushed commits/i)
    end

    it "does not require Coding Mode takeover for an existing branch-backed Job" do
      chat_session.update!(mode: "planning")

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/no pushed commits/i)
    end

    it "refuses when the workspace has no pushed commits ahead of the default branch" do
      stub_ahead_commits(commits: [])

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/no pushed commits/i)
    end

    it "refuses when the coding branch has not been pushed yet" do
      stub_repository_content(repository, ref: "main", files: {})
      expect(client).not_to receive(:compare_commits)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/no pushed commits/i)
    end

    it "fails instead of treating repository content outages as no commits" do
      stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("mirror and host unavailable"))
      expect(client).not_to receive(:compare_commits)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_failure
      expect(result.message).to match(/Repository content error/i)
    end

    it "refuses when GitHub reports the PR as not mergeable" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9, mergeable: false)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_refused
      expect(result.message).to match(/not mergeable/i)
      expect(job.reload).to be_coding
      expect(client).to have_received(:pull_request).once
    end

    it "polls unknown mergeability until GitHub reports the PR is mergeable" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeability_sequence(nil, true, head_shas: %w[initialsha headsha123])
      stub_merge(number: 9)
      sleeper = instance_double(Proc, call: nil)

      result = described_class.land(job: job, user: owner, client: client,
        mergeability_poll_interval: 1, mergeability_wait_ceiling: 3, sleeper: sleeper)

      expect(result).to be_success
      expect(sleeper).to have_received(:call).with(1).once
      expect(client).to have_received(:merge_pull_request)
        .with("acme/widgets", 9, hash_including(sha: "headsha123"))
    end

    it "polls unknown mergeability and refuses immediately once GitHub reports a conflict" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeability_sequence(nil, false)
      sleeper = instance_double(Proc, call: nil)
      expect(client).not_to receive(:merge_pull_request)

      result = described_class.land(job: job, user: owner, client: client,
        mergeability_poll_interval: 1, mergeability_wait_ceiling: 3, sleeper: sleeper)

      expect(result).to be_refused
      expect(result.message).to eq("GitHub reports PR #9 is not mergeable.")
      expect(sleeper).to have_received(:call).once
    end

    it "returns a retryable refusal when mergeability remains unknown for the whole wait" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeability_sequence(nil, nil, nil, nil)
      sleeper = instance_double(Proc, call: nil)
      expect(client).not_to receive(:merge_pull_request)

      result = described_class.land(job: job, user: owner, client: client,
        mergeability_poll_interval: 1, mergeability_wait_ceiling: 3, sleeper: sleeper)

      expect(result).to be_refused
      expect(result.message).to eq("GitHub has not finished computing mergeability for PR #9; retry emergency land shortly.")
      expect(sleeper).to have_received(:call).exactly(3).times
    end

    it "does not retire queued zero-run ownership when a non-mutating safety check refuses landing" do
      workflow = Workflow.create!(job:, trigger_kind: "initial", state: "queued")
      unit = WorkUnit.new(workflow:, state: "queued")
      allow(WorkUnits::Ownership).to receive(:active_units_for_job).with(job).and_return([ unit ])
      allow(WorkUnits::WorkflowCancellation).to receive(:cancel!)
      allow(unit).to receive(:preempt!)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result.message).to match(/no pushed commits/i)
      expect(WorkUnits::WorkflowCancellation).not_to have_received(:cancel!)
      expect(unit).not_to have_received(:preempt!)
    end
  end

  describe "unexpected GitHub failures" do
    let(:sleeper) { instance_double(Proc, call: nil) }
    let(:retry_randomizer) { -> { 0.5 } }

    it "retries a 500 response and succeeds on the next PR create attempt" do
      error = Octokit::InternalServerError.new(status: 500, body: { message: "down" })
      stub_ahead_commits
      ambiguous = false
      checked_after_failure = false
      allow(client).to receive(:open_pull_request_for_head) do
        checked_after_failure = true if ambiguous
        nil
      end
      allow(client).to receive(:create_pull_request) do
        unless ambiguous
          ambiguous = true
          raise error
        end
        expect(checked_after_failure).to be(true)

        OpenStruct.new(number: 9)
      end
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)

      result = described_class.land(job: job, user: owner, client: client, sleeper: sleeper,
        retry_randomizer: retry_randomizer)

      expect(result).to be_success
      expect(job.reload.pr_number).to eq(9)
      expect(checked_after_failure).to be(true)
      expect(sleeper).to have_received(:call).with(1.second).once
    end

    it "adopts a PR created despite an ambiguous 500 response without retrying create" do
      error = Octokit::InternalServerError.new(status: 500, body: { message: "down" })
      existing_pr = OpenStruct.new(number: 9)
      stub_ahead_commits
      allow(client).to receive(:open_pull_request_for_head).and_return(nil, existing_pr)
      allow(client).to receive(:create_pull_request).and_raise(error)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9)

      result = described_class.land(job: job, user: owner, client: client, sleeper: sleeper,
        retry_randomizer: retry_randomizer)

      expect(result).to be_success
      expect(client).to have_received(:create_pull_request).once
      expect(sleeper).not_to have_received(:call)
    end

    it "exhausts the bounded retry budget and leaves the Job and branch reusable" do
      error = Octokit::ServiceUnavailable.new(status: 503, body: { message: "down" })
      stub_ahead_commits
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:create_pull_request).and_raise(error)

      result = described_class.land(job: job, user: owner, client: client, sleeper: sleeper,
        pr_create_max_attempts: 3, pr_create_initial_delay: 4, pr_create_max_delay: 5,
        retry_randomizer: -> { 1.0 })

      expect(result).to be_failure
      expect(result.message).to include("after 3 attempts", "Job and branch are still available", "retry emergency land")
      expect(client).to have_received(:create_pull_request).exactly(3).times
      expect(sleeper).to have_received(:call).with(5).twice
      expect(job.reload).to have_attributes(state: "coding", branch_name: "syrus/emergency-1", pr_number: nil)
    end

    it "fails immediately for a non-retryable GitHub error" do
      error = Octokit::Unauthorized.new(status: 401, body: { message: "bad credentials" })
      stub_ahead_commits
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:create_pull_request).and_raise(error)

      result = described_class.land(job: job, user: owner, client: client, sleeper: sleeper,
        retry_randomizer: retry_randomizer)

      expect(result).to be_failure
      expect(result.message).to include("GitHub error", "bad credentials")
      expect(client).to have_received(:create_pull_request).once
      expect(sleeper).not_to have_received(:call)
    end

    it "returns a failure result instead of raising when GitHub reports the merge failed" do
      stub_ahead_commits
      stub_open_pr(number: 9)
      stub_mergeable_pr(number: 9)
      stub_merge(number: 9, merged: false)

      result = described_class.land(job: job, user: owner, client: client)

      expect(result).to be_failure
      expect(job.reload).to be_coding
    end
  end
end
