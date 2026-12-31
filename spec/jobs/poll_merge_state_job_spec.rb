require "rails_helper"
require "ostruct"

RSpec.describe PollMergeStateJob, :ci_only do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let_it_be(:job) { Factories.job(user: user, repository: repository, pr_number: 7, branch_name: "syrus/issue-42-1") }

  def mark_workflows_succeeded_for_polling!(target)
    target.runs.active.update_all(state: "succeeded", finished_at: Time.current)
    target.workflows.update_all(state: "succeeded")
    WorkUnits::TerminalWorkflowSync.for_job(target)
  end

  # Most examples exercise the PR-reported base; the live base-branch tip is
  # covered by its own describe below.
  before do
    allow_any_instance_of(described_class).to receive(:live_base_sha).and_return(nil)
  end

  def pr(mergeable_state: "clean", mergeable: true, merged: false, state: "open", head_sha: "abc", base_ref: "main", base_sha: "base", merge_commit_sha: nil)
    repo = OpenStruct.new(full_name: "acme/widgets")
    OpenStruct.new(
      merged: merged,
      merge_commit_sha: merge_commit_sha,
      state: state,
      mergeable: mergeable,
      mergeable_state: mergeable_state,
      labels: [],
      head: OpenStruct.new(repo: repo, sha: head_sha),
      base: OpenStruct.new(repo: repo, ref: base_ref, sha: base_sha)
    )
  end

  def review(login: "reviewer", submitted_at: nil)
    OpenStruct.new(
      state: "APPROVED",
      commit_id: "abc",
      author_association: "MEMBER",
      user: OpenStruct.new(login: login),
      submitted_at: submitted_at
    )
  end

  before do
    job.mark_implemented! if job.may_mark_implemented?
    job.save!
    mark_workflows_succeeded_for_polling!(job)
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr)
    allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([ review ])
    allow_any_instance_of(GithubClient).to receive(:pr_issue_comments).and_return([])
    allow_any_instance_of(GithubClient).to receive(:pr_commits).and_return([])
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).and_return("base")
    allow_any_instance_of(GithubClient).to receive(:list_open_pull_requests).and_return([])
  end

  it "marks clean approved PRs approved for the landing queue" do
    expect {
      described_class.perform_now(job.id)
    }.to change { job.reload.state }.to("approved")

    expect(job.approved_at).to be_present
  end

  # Regression: a Job approved by an operator, force-failed by runaway
  # protection, and brought back to :implemented by a retry still carried the
  # operator's approval columns. This poll read them as approval and
  # re-approved the Job as `github_review` with no review behind it, replacing
  # the operator's record, so the landing it launched failed "PR is not
  # approved".
  it "does not treat leftover approval metadata on an implemented Job as approval" do
    allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])
    job.update_columns(approved_at: 2.hours.ago, approved_via: "operator", approved_by_user_id: user.id)

    expect { described_class.perform_now(job.id) }.not_to change { job.reload.state }.from("implemented")
    expect(job.approved_via).to eq("operator")
  end

  # Regression: GitHub's ETag does not change when it finishes computing
  # mergeability, so the response cache kept serving an "unknown" PR as 304
  # Not Modified. The landing queue waited on GitHub indefinitely instead of
  # rebasing a PR that had become conflicted.
  it "re-reads a cached unknown mergeability live and rebases the conflicted PR" do
    job.approve!(via: "github_review")
    allow_any_instance_of(GithubClient).to receive(:pull_request)
      .with("acme/widgets", 7, bypass_cache: false)
      .and_return(pr(mergeable_state: "unknown", mergeable: nil))
    allow_any_instance_of(GithubClient).to receive(:pull_request)
      .with("acme/widgets", 7, bypass_cache: true)
      .and_return(pr(mergeable_state: "dirty", mergeable: false))

    described_class.perform_now(job.id)

    expect(job.reload.github_mergeable_state).to eq("dirty")
    expect(job.workflows.where(trigger_kind: "rebase").count).to eq(1)
  end

  it "does not bypass the cache when the cached answer is definite" do
    expect_any_instance_of(GithubClient).to receive(:pull_request)
      .with("acme/widgets", 7, bypass_cache: false).once.and_return(pr(mergeable_state: "clean"))

    described_class.perform_now(job.id)
  end

  it "retries only mergeability persistence after lock contention" do
    attempts = 0
    allow(PollingPersistenceRetry).to receive(:sleep)
    allow_any_instance_of(Job).to receive(:update!).and_wrap_original do |original, *args|
      next original.call(*args) unless original.receiver.id == job.id

      attempts += 1
      raise ActiveRecord::LockWaitTimeout, "lock wait timed out" if attempts == 1

      original.call(*args)
    end
    expect_any_instance_of(GithubClient).to receive(:pull_request).once.and_return(pr)

    expect {
      described_class.perform_now(job.id)
    }.to change { job.reload.state }.to("approved")

    expect(attempts).to eq(2)
    expect(job.workflows.where(trigger_kind: "rebase")).to be_empty
  end

  it "interleaves landing and merge-state ticks without a throwaway auto-merge or duplicate rebase" do
    job.approve!(via: "github_review")
    job.update!(github_mergeable_state: "dirty", mergeability_checked_at: Time.current)
    poll_fetched = Queue.new
    release_poll = Queue.new
    errors = Queue.new
    dirty_pr = pr(mergeable_state: "dirty", mergeable: false)
    allow_any_instance_of(GithubClient).to receive(:pull_request) do
      poll_fetched << true
      release_poll.pop
      dirty_pr
    end

    poller = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.perform_now(job.id)
      rescue StandardError => e
        errors << e
      end
    end
    poll_fetched.pop

    landing = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        LandingQueueProcessor.try_land!(Job.find(job.id))
      rescue StandardError => e
        errors << e
      end
    end
    landing.join
    release_poll << true
    poller.join
    raise errors.pop unless errors.empty?

    # Repeated ticks race with the already-active rebase in production. Both
    # paths must remain idempotent even when invoked directly in the spec.
    LandingQueueProcessor.try_land!(job.reload)
    described_class.perform_now(job.id)

    expect(job.workflows.where(trigger_kind: "rebase").count).to eq(1)
    expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(0)
    expect(job.workflows.where(trigger_kind: "auto_merge", state: "cancelled")).to be_empty
    expect(job.reload).to be_approved
  end

  it "lands exactly once after a required rebase succeeds and mergeability refreshes clean" do
    job.approve!(via: "github_review")
    job.update!(github_mergeable_state: "dirty", mergeability_checked_at: Time.current)
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
      pr(mergeable_state: "dirty", mergeable: false)
    )

    described_class.perform_now(job.id)
    rebase = job.workflows.where(trigger_kind: "rebase").sole
    expect(rebase).to be_queued
    rebase.start!
    rebase.save!
    rebase.succeed!
    rebase.save!

    expect(job.reload).to be_approved
    expect(job.workflows.where(trigger_kind: "auto_merge")).to be_empty

    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
      pr(mergeable_state: "clean", mergeable: true)
    )

    expect {
      described_class.perform_now(job.id)
    }.to change { job.workflows.where(trigger_kind: "auto_merge").count }.by(1)

    LandingQueueProcessor.try_land!(job.reload)
    described_class.perform_now(job.id)

    expect(job.workflows.where(trigger_kind: "rebase").count).to eq(1)
    expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
    expect(job.workflows.where(trigger_kind: "auto_merge", state: "cancelled")).to be_empty
    expect(job.reload).to be_landing
  end

  it "short-circuits when polling is paused, even if the child job was already queued" do
    AppSetting.current.update!(polling_paused: true)

    expect_any_instance_of(GithubClient).not_to receive(:pull_request)

    expect {
      described_class.perform_now(job.id)
    }.not_to change { job.reload.pr_mergeable_checked_at }
  ensure
    AppSetting.current.update!(polling_paused: false)
  end

  it "uses the cached GitHub client path for periodic polling" do
    expect_any_instance_of(GithubClient)
      .to receive(:pull_request)
      .with("acme/widgets", 7, bypass_cache: false)
      .and_return(pr)

    described_class.perform_now(job.id)
  end

  it "closes a fetched merged PR through the normal merged-PR lifecycle" do
    active_run = job.initial_run
    active_run.update_columns(state: "running", started_at: Time.current, finished_at: nil)
    job.update!(grace_period_expires_at: 2.days.from_now)
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
      pr(merged: true, state: "closed", merge_commit_sha: "landed123")
    )
    allow_any_instance_of(GithubClient).to receive(:delete_branch).and_return(true)

    described_class.perform_now(job.id)

    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_merged")
    expect(job.landed_sha).to eq("landed123")
    expect(job.finished_at).to be_present
    expect(job.grace_period_expires_at).to be_nil
    expect(job.branch_deleted_at).to be_present
    expect(active_run.reload).to be_cancelled
  end

  it "does not delete a matching base-repository branch when a fork external PR merges" do
    external_job = Job.create!(
      user: user,
      owner_user: user,
      repository: repository,
      kind: "external_pr",
      state: "implemented",
      external_pr_number: 17,
      external_pr_fork: true,
      branch_name: "develop",
      issue_title: "Contributor change"
    )
    fork_pr = pr(merged: true, state: "closed", merge_commit_sha: "landed123")
    fork_pr.head = OpenStruct.new(
      repo: OpenStruct.new(full_name: "contributor/widgets"),
      ref: "develop",
      sha: "abc"
    )
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(fork_pr)
    delete_stub = stub_request(:delete, "https://api.github.com/repos/acme/widgets/git/refs/heads/develop")

    described_class.perform_now(external_job.id)

    expect(external_job.reload).to be_closed
    expect(external_job.branch_deleted_at).to be_nil
    expect(delete_stub).not_to have_been_requested
  end

  it "delays autonomous polling while the persisted rate limit is exhausted" do
    user.update!(
      gh_rate_limit_remaining: 0,
      gh_rate_limit_reset_at: 30.minutes.from_now,
      gh_rate_limit_observed_at: Time.current
    )

    expect_any_instance_of(GithubClient).not_to receive(:pull_request)

    expect {
      described_class.perform_now(job.id)
    }.to have_enqueued_job(described_class).with(job.id)
  end

  it "treats TooManyRequests as coordinated autonomous poll backoff" do
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_raise(Octokit::TooManyRequests.new)

    expect {
      described_class.perform_now(job.id)
    }.to have_enqueued_job(described_class).with(job.id)
  end

  it "does not fail the poll when fetching reviews hits a transient GitHub error" do
    error = Octokit::BadGateway.new(status: 502, body: { message: "Bad Gateway" })
    allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_raise(error)
    allow(Rails.logger).to receive(:warn)

    expect { described_class.perform_now(job.id) }.not_to raise_error
    expect(job.reload.state).to eq("implemented")
    expect(Rails.logger).to have_received(:warn).with(
      /\[PollMergeStateJob\] #{job.slug}: transient GitHub polling failure — Octokit::BadGateway:/
    )
  end

  it "fetches the PR from effective_pr_repository when it differs from repository" do
    upstream = Factories.repository(user: user, owner: "upstream-org", name: "widgets", auto_merge_enabled: true)
    fork_job = Factories.job(user: user, repository: repository, pr_number: 8, pr_repository: upstream,
                             branch_name: "syrus/issue-42-x")
    fork_job.mark_implemented! if fork_job.may_mark_implemented?
    fork_job.save!
    mark_workflows_succeeded_for_polling!(fork_job)

    expect_any_instance_of(GithubClient)
      .to receive(:pull_request)
      .with("upstream-org/widgets", 8, bypass_cache: false)
      .and_return(pr)

    described_class.perform_now(fork_job.id)
  end

  it "re-approves after a cancelled transient auto-merge attempt" do
    cancelled = Workflows::AutoMerge.instantiate(job: job)
    cancelled.cancel!
    cancelled.save!
    job.update!(state: "implemented", approved_at: nil)

    expect {
      described_class.perform_now(job.id)
    }.to change { job.reload.state }.from("implemented").to("approved")
  end

  it "queues a clean child instead of merging it before its parent" do
    parent = Factories.job(user: user, repository: repository, issue_number: 41, pr_number: 6)
    job.update!(parent_job: parent)

    described_class.perform_now(job.id)

    expect(job.reload).to be_approved
    entry = LandingQueueProcessor.entries(Job.where(id: job.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_to_merge", params: { slug: parent.slug } })
  end

  it "dispatches Rebase when approved but behind" do
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
      pr(mergeable_state: "behind", mergeable: false, base_ref: "syrus/parent", base_sha: "parent-sha")
    )

    expect {
      described_class.perform_now(job.id)
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

    workflow = job.workflows.where(trigger_kind: "rebase").last
    expect(workflow.artifact("rebase_base_branch")).to eq("syrus/parent")
    expect(workflow.artifact("rebase_base_sha")).to eq("parent-sha")
  end

  it "dispatches Rebase when unapproved but dirty" do
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "dirty", mergeable: false))
    allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])

    expect {
      described_class.perform_now(job.id)
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
  end

  it "does not instantiate a rebase workflow when stack dependencies are not ready" do
    parent = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 41,
      state: "implemented",
      branch_name: "syrus/issue-41-1",
      pr_number: 6
    )
    job.dependencies.create!(depends_on_job: parent, source: "manual")
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "dirty", mergeable: false))
    allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])

    expect(job.reload).not_to be_dependencies_satisfied_for_execution

    expect {
      described_class.perform_now(job.id)
    }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
  end

  it "does not instantiate a rebase workflow when a dependency was cancelled" do
    parent = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 41,
      state: "closed",
      closure_reason: "cancelled",
      branch_name: "syrus/issue-41-1",
      pr_number: 6
    )
    job.dependencies.create!(depends_on_job: parent, source: "manual")
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "dirty", mergeable: false))
    allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])

    expect(job.reload).to be_dependencies_failed_for_execution

    expect {
      described_class.perform_now(job.id)
    }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
  end

  describe "lock contention" do
    it "retries a lock wait and completes the poll when contention clears" do
      calls = 0
      allow_any_instance_of(described_class).to receive(:poll_merge_state) do
        calls += 1
        raise ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded" if calls == 1
      end

      expect { described_class.new.perform(job.id) }.not_to raise_error
      expect(calls).to eq(2)
    end

    it "skips the poll without raising when the lock wait persists" do
      calls = 0
      allow_any_instance_of(described_class).to receive(:poll_merge_state) do
        calls += 1
        raise ActiveRecord::Deadlocked, "Deadlock found"
      end

      expect { described_class.new.perform(job.id) }.not_to raise_error
      expect(calls).to eq(described_class::LOCK_RETRY_ATTEMPTS + 1)
    end

    it "logs the backtrace and lock holders when the lock wait persists" do
      allow_any_instance_of(described_class).to receive(:poll_merge_state)
        .and_raise(ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded")
      allow(MysqlLockDiagnostics).to receive(:snapshot).and_return([ { "trx_id" => "42", "statement" => "UPDATE jobs" } ])
      messages = []
      allow(Rails.logger).to receive(:warn) { |msg| messages << msg.to_s }

      described_class.new.perform(job.id)

      persisted = messages.filter_map do |message|
        JSON.parse(message)
      rescue JSON::ParserError
        nil
      end.find { |message| message["event"] == "poll_merge_state_persistence_contention" }
      expect(persisted).to include(
        "transaction_boundary" => "PollMergeStateJob#poll_merge_state",
        "job_id" => job.id,
        "attempt" => described_class::LOCK_RETRY_ATTEMPTS + 1,
        "max_attempts" => described_class::LOCK_RETRY_ATTEMPTS + 1,
        "exhausted" => true,
        "error_class" => "ActiveRecord::LockWaitTimeout",
        "error_message" => "Lock wait timeout exceeded"
      )
      expect(persisted.dig("lock_holders", 0, "statement")).to eq("UPDATE jobs")

      event = BackendExceptionEvent.where(job_class: "PollMergeStateJob").last
      expect(event).to be_present
      expect(event.exception_class).to eq("ActiveRecord::LockWaitTimeout")
      expect(event.backtrace).to be_present
      expect(event.job_id).to eq(job.id)
      expect(event.metadata).to include("transaction_boundary" => "PollMergeStateJob#poll_merge_state")
    end

    it "redacts credentials from exhausted lock diagnostics" do
      secret = "github_pat_secret123"
      error = ActiveRecord::LockWaitTimeout.new(
        "waiting for https://x-access-token:#{secret}@github.com"
      )
      error.set_backtrace([ "app/jobs/poll_merge_state_job.rb:1: https://x-access-token:#{secret}@github.com" ])
      allow_any_instance_of(described_class).to receive(:poll_merge_state)
        .and_raise(error)
      allow(MysqlLockDiagnostics).to receive(:snapshot).and_return([
        { "statement" => "UPDATE jobs /* https://x-access-token:#{secret}@github.com */" }
      ])
      messages = []
      allow(Rails.logger).to receive(:warn) { |message| messages << message.to_s }

      described_class.new.perform(job.id)

      diagnostic = messages.find { |message| message.include?("poll_merge_state_persistence_contention") }
      expect(diagnostic).to include("[REDACTED]")
      expect(diagnostic).not_to include(secret)

      event = BackendExceptionEvent.where(job_class: "PollMergeStateJob").last
      expect(event.message).to include("[REDACTED]")
      expect(event.backtrace).to include("[REDACTED]")
      expect(event.metadata.to_json).to include("[REDACTED]")
      expect(event.attributes.to_json).not_to include(secret)
    end
  end

  describe "external PR ingest readiness gate" do
    def failed_ingest_external_job(state: "failed")
      external_job = Job.create!(
        user: user, repository: repository,
        kind: "external_pr", state: "implemented",
        external_pr_number: 55, branch_name: "dependabot/bundler/sqlite3-2.9.4"
      )
      external_job.update_columns(state: state)
      external_job
    end

    before do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "dirty", mergeable: false))
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])
    end

    it "does not dispatch Rebase when the external PR's ingest workflow failed and has not been retried" do
      external_job = failed_ingest_external_job
      Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", state: "failed")

      expect {
        described_class.perform_now(external_job.id)
      }.not_to change { external_job.workflows.where(trigger_kind: "rebase").count }
    end

    it "dispatches Rebase for an external PR once ingestion has been explicitly retried" do
      external_job = failed_ingest_external_job(state: "implemented")
      Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", state: "failed", created_at: 1.hour.ago)
      Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", state: "succeeded", created_at: Time.current)

      expect {
        described_class.perform_now(external_job.id)
      }.to change { external_job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end
  end

  describe "proactive rebase is limited to the front of the landing queue" do
    before do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
        pr(mergeable_state: "behind", mergeable: false)
      )
    end

    def approved_sibling(pr_number, approved_at)
      sibling = Factories.job(user: user, repository: repository, pr_number: pr_number, branch_name: "syrus/sib-#{pr_number}")
      sibling.update_columns(state: "approved", approved_at: approved_at, approved_via: "operator")
      sibling
    end

    it "skips the rebase for an approved Job far back in the queue" do
      job.update_columns(state: "approved", approved_at: 1.minute.ago, approved_via: "operator")
      # Fill the prefetch window with siblings approved earlier, so the
      # target Job sorts behind all of them.
      LandingQueueProcessor::REBASE_PREFETCH_DEPTH.times do |i|
        approved_sibling(100 + i, (10 + i).minutes.ago)
      end

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "still rebases an approved Job at the front of the queue" do
      job.update_columns(state: "approved", approved_at: 30.minutes.ago, approved_via: "operator")
      approved_sibling(200, 1.minute.ago) # approved later → sorts behind the target

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end
  end

  it "does not dispatch Rebase when the latest no-op rebase already covered the same head/base" do
    Workflows::Rebase.instantiate(job: job).update!(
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
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "behind", mergeable: false))

    expect {
      described_class.perform_now(job.id)
    }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
  end

  it "dispatches Rebase when GitHub's PR base sha is stale after a no-op rebase" do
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
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "behind", mergeable: false, base_sha: "old-base"))
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("new-live-base")

    expect {
      described_class.perform_now(job.id)
    }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
  end

  describe "failed rebase cooldown" do
    before do
      AppSetting.current.update!(rebase_failure_cooldown_minutes: 60)
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
        pr(mergeable_state: "dirty", mergeable: false, head_sha: "abc", base_sha: "base")
      )
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])
    end

    def failed_agent_rebase!(finished_at:, pre_sha: "abc", base_sha: "base")
      workflow = Workflows::Rebase.instantiate(
        job: job,
        artifacts: {
          "auto_rebase_result" => {
            "succeeded" => false,
            "reason" => "conflict",
            "pre_sha" => pre_sha,
            "base_sha" => base_sha
          }
        }
      )
      workflow.steps.find_by!(kind: "agent_rebase").update!(state: "failed", finished_at: finished_at)
      workflow.update!(state: "failed", finished_at: finished_at)
      workflow
    end

    it "does not redispatch an unchanged recently failed agent rebase" do
      failed_agent_rebase!(finished_at: 10.minutes.ago)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "redispatches when the PR head changes" do
      failed_agent_rebase!(finished_at: 10.minutes.ago, pre_sha: "old-head")

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end

    it "redispatches after the cooldown expires" do
      failed_agent_rebase!(finished_at: 61.minutes.ago)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end
  end

  it "waits on failing checks instead of rebasing" do
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "blocked", mergeable: false))

    expect {
      described_class.perform_now(job.id)
    }.not_to change(Workflow, :count)
  end

  [ "unknown", "has_hooks" ].each do |mergeable_state|
    it "waits while mergeable_state is #{mergeable_state.inspect}" do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: mergeable_state, mergeable: nil))

      expect {
        described_class.perform_now(job.id)
      }.not_to change(Workflow, :count)

      expect(job.reload).to be_implemented
    end
  end

  it "skips when any non-terminal workflow exists" do
    Workflow.create!(job: job, trigger_kind: "pr_comment", state: "queued")

    expect {
      described_class.perform_now(job.id)
    }.not_to change(Workflow, :count)
  end

  it "uses external_pr_number when the Job has no Syrus-authored PR" do
    external = Factories.job(user: user, repository: repository, pr_number: nil)
    external.update!(state: "closed", closure_reason: "preempted",
                     external_pr_number: 99, finished_at: Time.current)
    mark_workflows_succeeded_for_polling!(external)
    expect_any_instance_of(GithubClient)
      .to receive(:pull_request)
      .with("acme/widgets", 99, bypass_cache: false)
      .and_return(pr)

    described_class.perform_now(external.id)
  end

  describe "review approval sync on approve_for_landing" do
    it "creates a JobApproval for a Syrus user whose GitHub review triggered landing approval" do
      reviewer = Factories.user(github_handle: "reviewer")
      submitted = 1.hour.ago
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([
        review(submitted_at: submitted.iso8601)
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.job_approvals.count }.by(1)

      approval = job.job_approvals.find_by(user: reviewer)
      expect(approval).to be_present
      expect(approval.approved_at).to be_within(1.second).of(submitted)
    end

    it "does not create a duplicate JobApproval when one already exists for the reviewer" do
      reviewer = Factories.user(github_handle: "reviewer")
      job.job_approvals.create!(user: reviewer, approved_at: 2.hours.ago)
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([
        review(submitted_at: 1.hour.ago.iso8601)
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.job_approvals.count }
    end

    it "does not create a JobApproval for an external approver with no Syrus account" do
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([
        review(login: "outsider", submitted_at: 1.hour.ago.iso8601)
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { JobApproval.count }

      expect(job.reload).to be_approved
    end
  end

  describe "stack rebase churn guard" do
    # A stack job must have open children so RebaseWorkflowSelector.stack_rebase? returns true.
    let_it_be(:parent_job) { Factories.job(user: user, repository: repository, issue_number: 41, pr_number: 6, branch_name: "syrus/issue-41-1") }
    let_it_be(:child_job)  { Factories.job(user: user, repository: repository, issue_number: 43, pr_number: 8, branch_name: "syrus/issue-43-1") }

    before do
      job.update!(parent_job: parent_job)
      child_job.update!(parent_job: job)
      mark_workflows_succeeded_for_polling!(child_job)
      mark_workflows_succeeded_for_polling!(parent_job)
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
        pr(mergeable_state: "dirty", mergeable: false)
      )
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])
    end

    it "skips stack rebase dispatch when the last cancel was due to unready deps and the parent hasn't changed" do
      blocked_at = 10.minutes.ago
      Workflows::StackRebase.instantiate(job: job).update!(
        state: "cancelled",
        artifacts: {
          "start_blocked_reason" => "stack_dependencies_not_ready",
          "start_blocked_at"     => blocked_at.iso8601
        }
      )
      parent_job.update_columns(updated_at: blocked_at - 1.minute)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "stack_rebase").count }
    end

    it "dispatches stack rebase when the parent job was updated after the last blocked cancel" do
      blocked_at = 10.minutes.ago
      Workflows::StackRebase.instantiate(job: job).update!(
        state: "cancelled",
        artifacts: {
          "start_blocked_reason" => "stack_dependencies_not_ready",
          "start_blocked_at"     => blocked_at.iso8601
        }
      )
      parent_job.update_columns(updated_at: blocked_at + 1.minute)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "stack_rebase").count }.by(1)
      expect(job.workflows.where(trigger_kind: "stack_rebase").last.work_unit).to be_present
    end

    it "dispatches stack rebase when there is no prior blocked cancel" do
      parent_job.update_columns(updated_at: 30.minutes.ago)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "stack_rebase").count }.by(1)
      expect(job.workflows.where(trigger_kind: "stack_rebase").last.work_unit).to be_present
    end

    it "does not automatically stack rebase while an Epic child has not produced a PR branch" do
      epic = Factories.epic(user: user, repository: repository)
      [ parent_job, job, child_job ].each { |stack_job| stack_job.update!(epic: epic) }
      Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 44,
        state: "running"
      )

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "stack_rebase").count }
    end

    it "does not dispatch stack rebase while an active merge train contains a related stack job" do
      epic = Factories.epic(user: user, repository: repository)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main", state: "grading")
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "stack_rebase").count }
    end

    it "skips stack rebase dispatch after an unchanged recent stack_agent_rebase failure" do
      workflow = Workflows::StackRebase.instantiate(
        job: job,
        artifacts: {
          StackRebasePlan::RESULTS_ARTIFACT => [
            {
              "job_id" => job.id,
              "result" => {
                "succeeded" => false,
                "reason" => "conflict",
                "pre_sha" => "abc",
                "base_sha" => "base"
              }
            }
          ]
        }
      )
      workflow.steps.find_by!(kind: "stack_agent_rebase").update!(state: "failed", finished_at: 10.minutes.ago)
      workflow.update!(state: "failed", finished_at: 10.minutes.ago)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "stack_rebase").count }
    end
  end

  describe "finalizing superseded Jobs whose external PR is terminal" do
    def superseded_job(external_pr_number: 99, closure_reason: "external_pr_superseded")
      job = Factories.job(user: user, repository: repository, pr_number: nil)
      job.update!(state: "closed", closure_reason: closure_reason,
                  external_pr_number: external_pr_number, finished_at: Time.current)
      mark_workflows_succeeded_for_polling!(job)
      job
    end

    it "finalizes to external_pr_merged and stops bumping mergeability when the external PR merged" do
      preempted = superseded_job
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(merged: true, state: "closed"))

      described_class.perform_now(preempted.id)

      expect(preempted.reload.closure_reason).to eq("external_pr_merged")
      expect(preempted.pr_mergeable_checked_at).to be_nil # persist_mergeability skipped
      transition = StateTransition.for_subject(preempted).recent.first
      expect(transition).to have_attributes(
        from_state: "closed", to_state: "closed", source: "system", event_name: "external_pr_terminal"
      )
      expect(transition.metadata).to include(
        "actor_type" => "system", "via" => "GitHub event", "closure_reason" => "external_pr_merged",
        "closure_references" => [ { "type" => "pr", "id" => 99 } ]
      )
    end

    it "finalizes to external_pr_closed when the external PR was closed unmerged" do
      preempted = superseded_job
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(merged: false, state: "closed"))

      described_class.perform_now(preempted.id)

      expect(preempted.reload.closure_reason).to eq("external_pr_closed")
    end

    it "leaves a superseded Job alone while its external PR is still open" do
      preempted = superseded_job
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(merged: false, state: "open"))

      described_class.perform_now(preempted.id)

      expect(preempted.reload.closure_reason).to eq("external_pr_superseded")
    end

    # Regression: a superseded (closed) Job whose tracked external PR is
    # still open but behind/dirty used to fall through
    # finalize_terminal_external_pr (which only acts on a terminal PR)
    # straight into dispatch_rebase, which called
    # RebaseWorkflowSelector.instantiate for a closed Job and blew up with
    # ActiveRecord::RecordInvalid (Workflow#job_must_be_open_on_create).
    [ "behind", "dirty" ].each do |mergeable_state|
      it "does not raise or schedule a rebase Workflow/WorkUnit for a closed Job with an open, #{mergeable_state} PR" do
        preempted = superseded_job
        allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
          pr(merged: false, state: "open", mergeable_state: mergeable_state, mergeable: false)
        )
        allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])

        expect {
          described_class.perform_now(preempted.id)
        }.to change(Workflow, :count).by(0).and change(WorkUnit, :count).by(0)

        expect(preempted.reload).to be_closed
        expect(preempted.closure_reason).to eq("external_pr_superseded")
      end
    end
  end

  describe "proactive rebase on commit-distance threshold" do
    let(:fake_clone) { instance_double(RepositoryBareClone) }

    before do
      allow(RepositoryBareClone).to receive(:new).and_return(fake_clone)
      allow(fake_clone).to receive(:sync!)
      allow(fake_clone).to receive(:commits_behind).and_return(21)
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(
        pr(mergeable_state: "clean", mergeable: true)
      )
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])
    end

    it "dispatches a rebase when commits_behind_base exceeds the threshold and mergeable_state is clean" do
      AppSetting.current.update!(proactive_rebase_commit_threshold: 20)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end

    it "does not dispatch a rebase when commits_behind_base equals the threshold" do
      allow(fake_clone).to receive(:commits_behind).and_return(20)
      AppSetting.current.update!(proactive_rebase_commit_threshold: 20)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "does not dispatch a rebase when commits_behind_base is below the threshold" do
      allow(fake_clone).to receive(:commits_behind).and_return(5)
      AppSetting.current.update!(proactive_rebase_commit_threshold: 20)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "does not dispatch a rebase when commits_behind_base is nil" do
      allow(fake_clone).to receive(:commits_behind).and_return(nil)
      AppSetting.current.update!(proactive_rebase_commit_threshold: 20)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "still applies all existing guards inside dispatch_rebase" do
      AppSetting.current.update!(proactive_rebase_commit_threshold: 20)
      allow(LandingQueueProcessor).to receive(:try_land!)
      job.update_columns(state: "approved", approved_at: 1.minute.ago, approved_via: "operator")
      LandingQueueProcessor::REBASE_PREFETCH_DEPTH.times do |i|
        sibling = Factories.job(user: user, repository: repository, pr_number: 100 + i, branch_name: "syrus/sib-#{100 + i}")
        sibling.update_columns(state: "approved", approved_at: (10 + i).minutes.ago, approved_via: "operator")
      end

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end
  end

  describe "commits_behind_base computation" do
    let(:fake_clone) { instance_double(RepositoryBareClone) }

    before do
      allow(RepositoryBareClone).to receive(:new).and_return(fake_clone)
      allow(fake_clone).to receive(:sync!)
      allow(fake_clone).to receive(:commits_behind).and_return(5)
    end

    it "stores the computed distance on the job" do
      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to eq(5)
    end

    it "does not rewrite the job when the computed distance is unchanged" do
      job.update_columns(commits_behind_base: 5, commits_behind_base_sha: "base")
      updates = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        sql = payload[:sql].to_s
        updates << sql if sql.include?("UPDATE") && sql.include?("commits_behind_base")
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.perform_now(job.id)
      end

      expect(updates).to be_empty
    end

    it "passes head_sha and base_sha from the PR to the bare clone" do
      expect(fake_clone).to receive(:commits_behind).with(head_sha: "abc", base_sha: "base")

      described_class.perform_now(job.id)
    end

    it "leaves commits_behind_base nil when the bare clone raises" do
      allow(fake_clone).to receive(:sync!).and_raise(GitRunner::GitError.new(["fetch"], 1, "error"))

      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to be_nil
    end

    it "leaves commits_behind_base nil when commits_behind returns nil" do
      allow(fake_clone).to receive(:commits_behind).and_return(nil)

      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to be_nil
    end

    it "syncs the effective_pr_repository bare clone" do
      expect(RepositoryBareClone).to receive(:new).with(repository).and_return(fake_clone)

      described_class.perform_now(job.id)
    end
  end

  # Regression: GitHub's base.sha is the base branch as of the PR's last
  # sync. A PR nobody had pushed to read "0 behind" while 169 commits behind
  # main, so no proactive rebase ever fired and an operator had to notice.
  describe "commits_behind_base against the live base branch" do
    let(:fake_clone) { instance_double(RepositoryBareClone) }

    before do
      allow(RepositoryBareClone).to receive(:new).and_return(fake_clone)
      allow(fake_clone).to receive(:sync!)
      allow_any_instance_of(described_class).to receive(:live_base_sha).and_return("livetip")
    end

    it "counts against the base branch tip, not the PR's stale base.sha" do
      expect(fake_clone).to receive(:commits_behind).with(head_sha: "abc", base_sha: "livetip").and_return(169)

      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to eq(169)
      expect(job.commits_behind_base_sha).to eq("livetip")
    end

    it "resolves the live tip of the PR's base ref through repository content" do
      revision = stub_repository_content(repository, files: {}, ref: "main")
      poller = described_class.new
      poller.instance_variable_set(:@job, job)
      allow(poller).to receive(:live_base_sha).and_call_original

      expect(poller.send(:live_base_sha, pr(base_ref: "main"))).to eq(revision.id)
    end

    it "recounts when the base branch moved though the PR itself did not" do
      job.update_columns(commits_behind_base: 0, commits_behind_base_sha: "oldtip",
                         mergeability_head_sha: "abc", mergeability_base_sha: "base")
      allow(fake_clone).to receive(:commits_behind).and_return(7)

      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to eq(7)
      expect(job.commits_behind_base_sha).to eq("livetip")
    end
  end

  describe "skipping the ancestry git fetch for non-actionable Jobs" do
    it "does not sync the bare clone when the PR already merged" do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(merged: true, state: "closed"))

      expect(RepositoryBareClone).not_to receive(:new)

      described_class.perform_now(job.id)
    end

    it "does not sync the bare clone when the PR was closed unmerged" do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(merged: false, state: "closed"))

      expect(RepositoryBareClone).not_to receive(:new)

      described_class.perform_now(job.id)
    end

    it "does not sync the bare clone when Syrus does not control the PR head (fork)" do
      fork_pr = pr
      fork_pr.head = OpenStruct.new(repo: OpenStruct.new(full_name: "someone-else/widgets"), sha: "abc")
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(fork_pr)

      expect(RepositoryBareClone).not_to receive(:new)

      described_class.perform_now(job.id)
    end

    it "does not sync the bare clone when the Job itself has already closed" do
      job.update_columns(state: "closed", closure_reason: "cancelled")
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(mergeable_state: "dirty", mergeable: false))

      expect(RepositoryBareClone).not_to receive(:new)

      described_class.perform_now(job.id)
    end

    it "still records mergeability (a cheap GitHub refresh) even when the git fetch is skipped" do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(merged: true, state: "closed"))

      described_class.perform_now(job.id)

      expect(job.reload.pr_mergeable_checked_at).to be_present
    end
  end

  describe "skipping the ancestry git fetch when head/base are unchanged since the last check" do
    let(:fake_clone) { instance_double(RepositoryBareClone) }

    before do
      AppSetting.current.update!(proactive_rebase_commit_threshold: 999)
      allow(RepositoryBareClone).to receive(:new).and_return(fake_clone)
      allow(fake_clone).to receive(:sync!)
      allow(fake_clone).to receive(:commits_behind).and_return(5)
      # Not approved, and mergeable_state stays "clean" -- avoids
      # dispatching a rebase, which would otherwise make later polls
      # short-circuit on the active-workflow guard before ever reaching
      # the ancestry check this describe block is about.
      allow_any_instance_of(GithubClient).to receive(:pr_reviews).and_return([])
    end

    it "does not re-sync the bare clone on a later poll when the PR head and base sha are unchanged" do
      described_class.perform_now(job.id)
      expect(job.reload.commits_behind_base).to eq(5)

      expect(RepositoryBareClone).not_to receive(:new)

      described_class.perform_now(job.id)
    end

    it "re-syncs the bare clone once the PR head sha changes" do
      described_class.perform_now(job.id)

      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(head_sha: "def"))
      expect(fake_clone).to receive(:commits_behind).with(head_sha: "def", base_sha: "base").and_return(3)

      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to eq(3)
    end

    it "re-syncs the bare clone once the PR base sha changes" do
      described_class.perform_now(job.id)

      allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr(base_sha: "new-base"))
      expect(fake_clone).to receive(:commits_behind).with(head_sha: "abc", base_sha: "new-base").and_return(2)

      described_class.perform_now(job.id)

      expect(job.reload.commits_behind_base).to eq(2)
    end
  end
end
