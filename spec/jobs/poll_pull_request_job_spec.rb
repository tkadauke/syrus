require "rails_helper"

RSpec.describe PollPullRequestJob, :ci_only do
  let(:user) { Factories.user(github_token: "ghp_test_token", github_handle: "operator") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", feedback_policy: "auto") }
  let(:job) do
    j = Factories.job(repository: repository, issue_number: 42)
    j.update!(branch_name: "syrus/issue-42-#{j.id}", pr_number: 7)
    j.initial_run.tap { |r| r.start!; r.succeed!; r.save! }
    mark_workflows_succeeded_for_polling!(j)
    j
  end

  let(:slug) { "acme/widgets" }
  let(:pr_url) { "https://api.github.com/repos/acme/widgets/pulls/7" }
  let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/7/reviews" }
  let(:issue_comments_url) { "https://api.github.com/repos/acme/widgets/issues/7/comments" }
  let(:review_comments_url) { "https://api.github.com/repos/acme/widgets/pulls/7/comments" }
  let(:issue_url) { "https://api.github.com/repos/acme/widgets/issues/42" }

  before do
    # Octokit appends ?per_page=100 etc. to every call; match any query string.
    stub_request(:get, issue_url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { number: 42, title: "Add greeting", body: "We need a greeting helper." }.to_json
    )
    # Allow branch deletion calls from the pr_merged close path (no-op 204 by default;
    # individual tests override if they need to verify the call or test error paths).
    stub_request(:delete, /api\.github\.com\/repos\/.*\/git\/refs\/heads\//).to_return(
      status: 204, body: ""
    )
  end

  def parse_warning(message)
    JSON.parse(message.to_s)
  rescue JSON::ParserError
    nil
  end

  def mark_workflows_succeeded_for_polling!(target)
    target.runs.active.update_all(state: "succeeded", finished_at: Time.current)
    target.workflows.update_all(state: "succeeded")
    WorkUnits::TerminalWorkflowSync.for_job(target)
    target.update!(state: "implemented")
  end

  def stub_pr(state: "open", merged: false, labels: [], head_sha: "deadbeef0000000000000000000000000000beef", base_sha: "base000000000000000000000000000000000000", merge_commit_sha: nil)
    stub_request(:get, pr_url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: {
        number: 7,
        state: state,
        merged: merged,
        merge_commit_sha: merge_commit_sha,
        labels: labels.map { |n| { name: n } },
        head: { sha: head_sha, ref: "syrus/issue-42-#{job.id}" },
        base: { sha: base_sha, ref: repository.default_branch }
      }.to_json
    )
  end

  def stub_check_runs(sha, runs)
    url = "https://api.github.com/repos/acme/widgets/commits/#{sha}/check-runs"
    stub_request(:get, url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { total_count: runs.size, check_runs: runs }.to_json
    )
  end

  def stub_reviews(reviews = [])
    stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: reviews.to_json
    )
  end

  def stub_issue_comments(comments = [])
    stub_request(:get, issue_comments_url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: comments.to_json
    )
  end

  def stub_review_comments(comments = [])
    stub_request(:get, review_comments_url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: comments.to_json
    )
  end

  def record_provider_transient_failure!(provider: "claude", issue_number:)
    failed_job = Factories.job_with_run(repository: repository, issue_number: issue_number, agent_provider: provider)
    Run.create!(
      job: failed_job,
      step: failed_job.latest_workflow.first_step,
      trigger_kind: "initial",
      state: "failed",
      agent_provider: provider,
      agent_outcome: "provider_transient",
      finished_at: 1.minute.ago
    )
  end

  def start_landing_workflow!(target)
    target.approve!(via: "operator")
    target.start_landing!
    target.save!
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: target)
    workflow.update_columns(state: "running", started_at: 1.minute.ago)
    workflow.work_unit.update_columns(state: "running")
    workflow
  end

  describe "close conditions" do
    it "delays autonomous polling while the persisted rate limit is exhausted" do
      reset_at = 30.minutes.from_now
      user.update!(
        gh_rate_limit_remaining: 0,
        gh_rate_limit_reset_at: reset_at,
        gh_rate_limit_observed_at: Time.current
      )

      expect_any_instance_of(GithubClient).not_to receive(:pull_request)

      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(described_class).with(job.id, manual: false)
    end

    it "treats TooManyRequests as coordinated autonomous poll backoff" do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_raise(Octokit::TooManyRequests.new)

      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(described_class).with(job.id, manual: false)
    end

    it "closes the Job with reason=pr_merged when the PR is merged" do
      stub_pr(state: "closed", merged: true, merge_commit_sha: "landed123")
      expect { described_class.perform_now(job.id) }.to change { job.reload.state }.to("closed")
      expect(job.closure_reason).to eq("pr_merged")
      expect(job.landed_sha).to eq("landed123")
    end

    it "starts a grace period and sets needs_attention when the upstream PR is closed but not merged" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)
      described_class.perform_now(job.id)
      reloaded = job.reload
      expect(reloaded.state).not_to eq("closed")
      expect(reloaded.needs_attention?).to be true
      expect(reloaded.needs_attention_reason).to eq("upstream_pr_closed")
      expect(reloaded.grace_period_expires_at).to be_present
    end

    it "closes the Job with reason=no_changes when a closed PR has no unique patches left" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("not_needed")
      stub_pr(state: "closed", merged: false)

      described_class.perform_now(job.id)

      expect(job.reload.closure_reason).to eq("not_needed")
    end

    it "closes the Job with reason=syrus_stop when the PR carries the syrus-stop label" do
      stub_pr(labels: %w[syrus-stop])
      described_class.perform_now(job.id)
      expect(job.reload.closure_reason).to eq("syrus_stop")
    end

    it "leaves the Job open on a new APPROVED review when auto-merge is enabled" do
      repository.update!(auto_merge_enabled: true)
      stub_pr
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: Time.current.iso8601, html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1", user: { login: "reviewer" } }
      ])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      described_class.perform_now(job.id)

      expect(job.reload).to be_open
      expect(job.state).to eq("approved")
      expect(job.approved_at).to be_present
      expect(job.approved_via).to eq("github_review")
      expect(job.approval_evidence).to eq("github_review_url" => "https://github.com/acme/widgets/pull/7#pullrequestreview-1")
      expect(job.closure_reason).to be_nil
    end

    it "clears approval when fresh PR feedback is queued after an APPROVED review" do
      repository.update!(auto_merge_enabled: false)
      user.update!(github_handle: "reviewer")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_pr
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: Time.current.iso8601, html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1", user: { login: "reviewer" } }
      ])
      stub_issue_comments([
        { id: 1, body: "please address this before manual merge",
          user: { login: "reviewer" }, created_at: 1.minute.ago.iso8601 }
      ])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      # The review that just got approved above never captured a
      # github_review_id (only record_github_review_approval! ran, not
      # ApprovalPropagator.approve), so clear_stale_approval! dismisses it
      # via the approved-review lookup fallback in
      # Job::ApprovalPropagator#dismiss, which actually calls the GitHub
      # dismiss API for review id 1.
      stub_request(:put, "#{reviews_url}/1/dismissals").to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: 1, state: "DISMISSED" }.to_json
      )

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      expect(job.reload).to be_open
      expect(job.state).to eq("implemented")
      expect(job.approved_via).to be_nil
      expect(job.approved_at).to be_nil
      expect(job.closure_reason).to be_nil
    end

    it "preempts an active landing workflow before queueing fresh PR feedback" do
      repository.update!(auto_merge_enabled: false)
      landing = start_landing_workflow!(job)
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_pr
      stub_reviews([])
      stub_issue_comments([
        { id: 1, body: "please address this before landing",
          user: { login: "operator" }, created_at: 1.minute.ago.iso8601 }
      ])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      expect(job.reload).to be_implemented
      expect(job.approved_at).to be_nil
      expect(landing.reload).to be_cancelled
    end

    it "retains fresh PR feedback behind unrelated active work" do
      active_workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)
      job.approve!(via: "operator")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_pr
      stub_reviews([])
      stub_issue_comments([
        { id: 1, body: "please address this after the visual review",
          user: { login: "operator" }, created_at: 1.minute.ago.iso8601 }
      ])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      feedback = job.workflows.where(trigger_kind: "pr_comment").last
      expect(job.reload).to be_implemented
      expect(job.approved_at).to be_nil
      expect(job.last_seen_comment_at).to be_present
      expect(feedback.work_unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::ActiveWorkLock::REASON
      )
      expect(active_workflow.work_unit.reload).to be_active
    end

    it "closes with reason=pr_merged after a manually merged approved PR when auto-merge is disabled" do
      repository.update!(auto_merge_enabled: false)
      stub_pr(state: "closed", merged: true)

      expect { described_class.perform_now(job.id) }.to change { job.reload.state }.to("closed")
      expect(job.closure_reason).to eq("pr_merged")
    end

    it "keeps the Job open (transitions to approved) on a new APPROVED review when auto-merge is disabled" do
      # An APPROVED review moves the Job to `approved` state — which
      # is still `open?` per Job#open? (== !closed? && !merged?). The
      # earlier assertion `not_to change { job.reload.state }` was a
      # misread of "keeps the Job open" as "doesn't change state";
      # they're separate concerns.
      stub_pr
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: Time.current.iso8601, html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1", user: { login: "reviewer" } }
      ])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      described_class.perform_now(job.id)

      expect(job.reload).to be_open
      expect(job.state).to eq("approved")
      expect(job.approved_via).to eq("github_review")
      expect(job.closure_reason).to be_nil
    end

    it "creates a JobApproval for the Syrus user matching the reviewer's GitHub login" do
      # Set the job owner's github_handle so they are resolved from the review login;
      # SelfPolicy requires the owner's approval for the job to become :approved
      user.update!(github_handle: "reviewer")
      stub_pr
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601, html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1", user: { login: "reviewer" } }
      ])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.job_approvals.count }.by(1)

      expect(job.job_approvals.find_by(user: user)).to be_present
      expect(job.reload.state).to eq("approved")
    end

    it "creates a JobApproval for the job owner when the reviewer has no Syrus account" do
      stub_pr
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601, html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1", user: { login: "external-approver" } }
      ])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.job_approvals.count }.by(1)

      expect(job.job_approvals.find_by(user: user)).to be_present
      expect(job.reload.state).to eq("approved")
    end
  end

  describe "follow-up dispatch" do
    let(:t1) { Time.parse("2026-05-02 05:00:00 UTC") }
    let(:t2) { Time.parse("2026-05-02 05:05:00 UTC") }

    before do
      stub_pr
      stub_reviews([])
      # CI branch fires too on every poll; default to "no checks" so
      # only the pr_comment branch can do anything in these tests.
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      # Stub classifier to return actionable by default; individual tests
      # override when they need to exercise non-actionable classification.
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      reviewer = Factories.user(github_handle: "reviewer")
      repository.repository_memberships.find_or_create_by!(user: reviewer) { |membership| membership.role = "read" }
    end

    it "instantiates a PrFeedback workflow and stashes comments as artifacts" do
      stub_issue_comments([
        { id: 1, body: "Could you also handle empty strings?",
          user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([
        { id: 2, body: "Breaks on nil", path: "lib/greet.rb", line: 5,
          diff_hunk: "@@\n+ \"Hello, #{nil}!\"",
          user: { login: "reviewer" }, created_at: t2.iso8601, pull_request_review_id: nil }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.work_unit).to have_attributes(kind: "pr_comment", state: "queued")
      comments = wf.artifact("pr_comments")
      expect(comments.size).to eq(2)
      expect(comments.map { |c| c["body"] }).to contain_exactly(
        "Could you also handle empty strings?", "Breaks on nil"
      )
      expect(comments.find { |c| c["path"] == "lib/greet.rb" }["line"]).to eq(5)
      expect(job.reload.last_seen_comment_at.utc).to be_within(1.second).of(t2)
      expect(job.reload.last_feedback_addressed_at).to be_nil
    end

    it "starts exactly one workflow for each comment created in the same second across polls" do
      first = { id: 11, body: "Fix the first edge case", user: { login: "reviewer" }, created_at: t1.iso8601 }
      second = { id: 12, body: "Fix the second edge case", user: { login: "reviewer" }, created_at: t1.iso8601 }
      stub_issue_comments([ first ])
      stub_review_comments([])

      described_class.perform_now(job.id)
      mark_workflows_succeeded_for_polling!(job)
      stub_issue_comments([ first, second ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      expect(job.workflows.where(trigger_kind: "pr_comment").count).to eq(2)
      expect(PrReviewComment.where(github_comment_id: [ 11, 12 ]).pluck(:handling_workflow_id)).to all(be_present)
    end

    it "starts exactly one workflow for a newly reported comment older than the watermark" do
      newer = { id: 21, body: "First reported feedback", user: { login: "reviewer" }, created_at: t2.iso8601 }
      older = { id: 22, body: "Late reported feedback", user: { login: "reviewer" }, created_at: t1.iso8601 }
      stub_issue_comments([ newer ])
      stub_review_comments([])

      described_class.perform_now(job.id)
      mark_workflows_succeeded_for_polling!(job)
      stub_issue_comments([ older, newer ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      expect(job.workflows.where(trigger_kind: "pr_comment").count).to eq(2)
      expect(PrReviewComment.find_by!(github_comment_id: 22).handling_workflow_id).to be_present
    end

    it "retries an ingested but unconsumed comment after a WorkUnit lock conflict" do
      stub_issue_comments([
        { id: 31, body: "Retry this feedback", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])
      original = WorkUnits::Launcher.method(:instantiate)
      attempts = 0
      allow(WorkUnits::Launcher).to receive(:instantiate) do |**args|
        if args[:kind] == "pr_comment" && attempts.zero?
          attempts += 1
          raise WorkUnits::Launcher::LockConflict.new(lock_key: "job:#{job.id}", work_unit: nil)
        end
        original.call(**args)
      end

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }
      expect(PrReviewComment.find_by!(github_comment_id: 31).handling_workflow_id).to be_nil

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      expect(attempts).to eq(1)
      expect(PrReviewComment.find_by!(github_comment_id: 31).handling_workflow_id).to be_present

      mark_workflows_succeeded_for_polling!(job)
      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }
    end

    it "does not enqueue a duplicate pr_comment workflow when a concurrent poller already consumed the comment" do
      # Simulates the race the `limits_concurrency` Solid Queue semaphore
      # doesn't fully guard against: two pollers both see the same "new"
      # comment against stale local state, e.g. because the
      # semaphore lapsed past `expires_at` or a Run was manually
      # re-enqueued. Here we model the concurrent winner's commit as
      # happening exactly at the point our poller reloads the Job inside
      # `with_lock` — the earliest moment it could observe it.
      stub_issue_comments([
        { id: 1, body: "Please fix this", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])
      concurrent_workflow = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "queued")

      concurrent_write_done = false
      allow_any_instance_of(Job).to receive(:reload).and_wrap_original do |original, *args|
        record = PrReviewComment.find_by(job: job, github_comment_id: 1)
        if !concurrent_write_done && record
          concurrent_write_done = true
          # A concurrent poller already attached this exact comment to its
          # workflow before we acquired the lock.
          record.update_columns(handling_workflow_id: concurrent_workflow.id, handling_state: "active")
          Job.where(id: job.id).update_all(last_seen_comment_at: t1)
        end
        original.call(*args)
      end

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }

      expect(job.workflows.where(trigger_kind: "pr_comment")).to contain_exactly(concurrent_workflow)
      expect(job.reload.last_seen_comment_at.utc).to be_within(1.second).of(t1)
    end

    def race_feedback_polls(poller, record)
      # Neither poll may dispatch until both see the same unowned row.
      observed = Queue.new
      allow(PrCommentIngester).to receive(:call).and_wrap_original do |original, **options|
        original.call(**options).tap do |result|
          next unless result.qualifying_records.any? { |row| row == record && row.handling_workflow_id.nil? }

          observed << Thread.current
          Thread.current.fetch(:feedback_barrier).wait(:observed_unowned_comment)
        end
      end

      dispatch = lambda do |barrier|
        Thread.current[:feedback_barrier] = barrier
        poller.perform_now(record.job_id)
      ensure
        Thread.current[:feedback_barrier] = nil
      end
      run_concurrent_writers([ dispatch, dispatch ], timeout: 65, barrier_timeout: 60) do
        expect(observed.size).to eq(2), "both polls must observe the unowned feedback before dispatch"
        expect(observed.pop).not_to equal(observed.pop)
        yield
      end
    end

    it "conforms to the exactly-once model when two real dispatches interleave", :ci_only do
      comment = { id: 41, body: "Fix the contended edge case", user: { login: "reviewer" }, created_at: t1 }
      stub_issue_comments([ comment ])
      stub_review_comments([])
      record = PrCommentIngester.call(
        job: job, pr_type: "direct", comment_kind: "issue", comments: [ Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"), comment) ],
        user: user, agent_provider: job.workflow_agent_provider
      ).qualifying_records.sole

      race_feedback_polls(described_class, record) do
        owned = PrReviewComment.find(record.id)
        feedback_workflows = job.workflows.where(trigger_kind: "pr_comment")

        expect(feedback_workflows.count).to eq(1)
        expect(owned.handling_workflow).to eq(feedback_workflows.first)
        expect(feedback_workflows.first.artifact("pr_review_comment_ids")).to eq([ record.id ])
      end
    end

    it "conforms to the external-PR model when later polls interleave after active-workflow intake", :ci_only do
      external_pr_job = Factories.job(user: user, repository: repository, kind: "external_pr", issue_number: nil, external_pr_number: 9, state: "implemented")
      watermark = 2.hours.ago
      comment_created_at = 1.hour.ago
      external_pr_job.update!(last_seen_comment_at: watermark)
      active = WorkUnits::Launcher.instantiate(kind: "external_pr_feedback", job: external_pr_job)
      comment = Sawyer::Resource.new(
        Sawyer::Agent.new("https://api.github.com"),
        id: 91,
        body: "Fix the feedback that arrived during the earlier pass",
        user: { login: "operator" },
        created_at: comment_created_at
      )
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )

      api = "https://api.github.com/repos/#{repository.slug}"
      stub_request(:get, "#{api}/pulls/9").to_return_json(body: { state: "open", merged: false })
      %w[reviews comments].each do |resource|
        stub_request(:get, "#{api}/pulls/9/#{resource}").with(query: hash_including({})).to_return_json(body: [])
      end
      stub_request(:get, "#{api}/issues/9/comments").with(query: hash_including({})).to_return_json(body: [ comment.to_h ])
      PollExternalPrJob.perform_now(external_pr_job.id)

      pending = PrReviewComment.find_by!(job: external_pr_job, github_comment_id: comment.id)
      expect(pending.handling_workflow_id).to be_nil
      expect(external_pr_job.reload.last_seen_comment_at).to be_within(1.second).of(watermark)

      active.update_columns(state: "succeeded")
      WorkUnits::TerminalWorkflowSync.for_job(external_pr_job)

      race_feedback_polls(PollExternalPrJob, pending) do
        pending.reload
        feedback_workflows = external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").order(:id)
        expect(feedback_workflows.count).to eq(2)
        expect(pending.handling_workflow).to eq(feedback_workflows.last)
        expect(feedback_workflows.last.artifact("pr_review_comment_ids")).to eq([ pending.id ])
      end
    end

    it "retries the contended comment transaction without replaying GitHub reads or the CI reaction" do
      stub_issue_comments([
        { id: 1, body: "Please fix this", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])
      allow(PollingPersistenceRetry).to receive(:sleep)
      lock_attempts = 0
      allow_any_instance_of(Job).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        next original.call(*args, &block) unless original.receiver.id == job.id

        lock_attempts += 1
        raise ActiveRecord::LockWaitTimeout, "lock wait timed out" if lock_attempts == 1

        original.call(*args, &block)
      end

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)
        .and change { Notification.count }.by(0)

      expect(lock_attempts).to be > 1
      expect(a_request(:get, pr_url)).to have_been_made.once
      expect(a_request(:get, issue_comments_url).with(query: hash_including({}))).to have_been_made.once
      expect(a_request(:get, review_comments_url).with(query: hash_including({}))).to have_been_made.once
      expect(a_request(:get, %r{/commits/.*/check-runs})).to have_been_made.once
    end

    it "schedules a contextual catch-up when comment transaction retries are exhausted" do
      stub_issue_comments([
        { id: 1, body: "Please fix this", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])
      allow(PollingPersistenceRetry).to receive(:sleep)
      messages = []
      allow(Rails.logger).to receive(:warn) { |message| messages << message }
      allow_any_instance_of(Job).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        next original.call(*args, &block) unless original.receiver.id == job.id

        raise ActiveRecord::LockWaitTimeout, "lock wait timed out"
      end

      workflow_count = job.workflows.where(trigger_kind: "pr_comment").count
      notification_count = Notification.count
      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(described_class).with(job.id)

      expect(job.workflows.where(trigger_kind: "pr_comment").count).to eq(workflow_count)
      expect(Notification.count).to eq(notification_count)

      exhaustion = messages.filter_map { |message| parse_warning(message) }.find { |payload| payload["exhausted"] == true }
      expect(exhaustion).to include(
        "boundary" => "pr_comment_transaction",
        "job_id" => job.id,
        "repository_id" => repository.id,
        "pr_repository_id" => repository.id,
        "pr_number" => 7
      )
      expect(messages.filter_map { |message| parse_warning(message) }).to include(
        include(
          "event" => "github_polling_persistence_catch_up_scheduled",
          "job_id" => job.id,
          "repository_id" => repository.id,
          "pr_number" => 7
        )
      )
      expect(a_request(:get, pr_url)).to have_been_made.once
      expect(a_request(:get, issue_comments_url).with(query: hash_including({}))).to have_been_made.once
      expect(a_request(:get, review_comments_url).with(query: hash_including({}))).to have_been_made.once
    end

    it "does not enqueue a duplicate pr_comment workflow when a conflicting WorkUnit slips past the active-unit precheck" do
      # `pending_followup?`'s active-unit check is a plain
      # unlocked SELECT with the same TOCTOU gap as the watermark race
      # above. Simulate it losing the race and confirm WorkUnits::Launcher
      # itself still refuses to materialize a second Workflow.
      stub_issue_comments([
        { id: 1, body: "Please fix this", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])
      existing = WorkUnits::Launcher.instantiate(kind: "chat_feedback", job: job)
      allow(WorkUnits::Ownership).to receive(:active_for_job?).and_return(false)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { Workflow.count }

      expect(job.workflows.where(trigger_kind: "pr_comment")).to be_empty
      expect(existing.work_unit.reload).to be_active
    end

    it "attaches markdown images from PR feedback comments to the Job" do
      # SsrfGuard fails closed on a host it cannot resolve, and
      # uploads.example.com resolves nowhere -- so without this the ingestor
      # declines the fetch and the example tests DNS rather than image
      # ingestion. The guard's own behavior is covered by ssrf_guard_spec.
      allow(SsrfGuard).to receive(:safe_host?).and_call_original
      allow(SsrfGuard).to receive(:safe_host?).with("uploads.example.com").and_return(true)
      image_body = "\x89PNG\r\n\x1A\nreview-image".b
      stub_request(:get, "https://uploads.example.com/state.png").to_return(
        status: 200,
        headers: { "Content-Type" => "image/png", "Content-Length" => image_body.bytesize.to_s },
        body: image_body
      )
      stub_issue_comments([
        { id: 1, body: "Broken state: ![screenshot](https://uploads.example.com/state.png)",
          user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([
        { id: 2, body: "Same image inline: ![again](https://uploads.example.com/state.png)",
          path: "app/views/widgets/show.html.erb", line: 12,
          user: { login: "reviewer" }, created_at: t2.iso8601, pull_request_review_id: nil }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.job_attachments.count }.by(1)
        .and change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      attachment = job.job_attachments.last
      expect(attachment.source_url).to eq("https://uploads.example.com/state.png")
      expect(attachment.file).to be_attached
      expect(attachment.file.download).to eq(image_body)
    end

    it "does not schedule feedback that was already addressed successfully" do
      job.update!(last_feedback_addressed_at: t2)
      [ [ 1, t1 ], [ 2, t2 ] ].each do |github_comment_id, handled_at|
        job.pr_review_comments.create!(
          pr_type: "direct", comment_kind: "issue", github_comment_id: github_comment_id,
          github_handle: "reviewer", attributed_to: "member", actionable: true,
          qualified_for_workflow: true, qualification_gate: "qualified",
          handling_state: "handled", handled_at: handled_at, actioned_at: handled_at,
          actioned_by: "workflow"
        )
      end
      stub_issue_comments([
        { id: 1, body: "old feedback",
          user: { login: "reviewer" }, created_at: t1.iso8601 },
        { id: 2, body: "addressed feedback",
          user: { login: "reviewer" }, created_at: t2.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }
    end

    it "fires when at least one comment is newer than the addressed feedback watermark — and stashes the full thread + cutoff" do
      t3 = Time.parse("2026-05-02 05:10:00 UTC")
      job.update!(last_feedback_addressed_at: t2)
      stub_issue_comments([
        { id: 1, body: "old feedback",
          user: { login: "reviewer" }, created_at: t1.iso8601 },
        { id: 2, body: "fresh feedback",
          user: { login: "reviewer" }, created_at: t3.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      # Full thread is preserved so the agent sees the arc — prior
      # rounds + new feedback both rendered, with [NEW] tagging via
      # the cutoff timestamp.
      expect(wf.artifact("pr_comments").map { |c| c["body"] }).to eq([ "old feedback", "fresh feedback" ])
      expect(wf.artifact("feedback_cutoff")).to eq(t2.iso8601)
    end

    it "stamps pr_feedback_iteration = 1 on the first pr_comment workflow" do
      stub_issue_comments([
        { id: 1, body: "Please fix this", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(job.id)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.artifact("pr_feedback_iteration")).to eq(1)
      expect(wf.artifact("pr_feedback_auto")).to be true
    end

    it "increments pr_feedback_iteration for each subsequent pr_comment workflow" do
      Workflow.create!(job: job, trigger_kind: "pr_comment", state: "succeeded")
      stub_issue_comments([
        { id: 1, body: "Another fix", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(job.id)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.artifact("pr_feedback_iteration")).to eq(2)
    end

    it "stores pr_feedback_source_handle from the first qualifying comment's github_handle" do
      user.update!(github_handle: "op-dev")
      stub_issue_comments([
        { id: 1, body: "Change the algorithm", user: { login: "op-dev" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(job.id)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.artifact("pr_feedback_source_handle")).to eq("op-dev")
    end

    it "manual polls retry feedback that was seen but not successfully addressed" do
      job.update!(last_seen_comment_at: t1)
      stub_issue_comments([
        { id: 1, body: "old but still unaddressed feedback",
          user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id, manual: true)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.artifact("pr_comments").map { |c| c["body"] }).to eq([ "old but still unaddressed feedback" ])
      expect(wf.artifact("feedback_cutoff")).to be_nil
    end

    it "uses an explicitly selected agent provider for PR feedback workflows" do
      stub_issue_comments([
        { id: 1, body: "Could you also handle empty strings?",
          user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id, manual: true, agent_provider: "codex")
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.agent_provider).to eq("codex")
      expect(wf.first_step.runs.last.agent_provider).to eq("codex")
    end

    it "DOES process operator-authored comments (Syrus runs under the operator's PAT today; the operator IS the reviewer)" do
      user.update!(github_handle: "operator")
      stub_issue_comments([
        { id: 1, body: "extract this into a helper",
          user: { login: "operator" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)
    end

    it "ignores issue comments authored by the configured Syrus GitHub App bot" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      stub_issue_comments([
        { id: 1, body: "## Coverage report\n\nLines: 91%",
          user: { login: "syrus-local[bot]", type: "Bot" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }

      expect(PrReviewComment.count).to eq(0)
      expect(job.reload.last_seen_comment_at).to be_nil
    end

    it "ignores review comments authored by the configured Syrus GitHub App bot" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      stub_issue_comments([])
      stub_review_comments([
        { id: 2, body: "Automated note", path: "lib/greet.rb", line: 5,
          diff_hunk: "@@\n+ puts 'hi'",
          user: { login: "syrus-local[bot]", type: "Bot" },
          created_at: t1.iso8601, pull_request_review_id: nil }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }

      expect(PrReviewComment.count).to eq(0)
      expect(job.reload.last_seen_comment_at).to be_nil
    end

    it "treats Bot users with the configured app slug as Syrus bot comments" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      stub_issue_comments([
        { id: 1, body: "Bot-authored coverage update",
          user: { login: "syrus-local", type: "Bot" }, created_at: t1.iso8601 },
        { id: 2, body: "Human feedback",
          user: { login: "reviewer" }, created_at: t2.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      wf = job.workflows.where(trigger_kind: "pr_comment").last
      expect(wf.artifact("pr_comments").map { |c| c["body"] }).to eq([ "Human feedback" ])
      expect(PrReviewComment.pluck(:body)).to eq([ "Human feedback" ])
      expect(job.reload.last_seen_comment_at.utc).to be_within(1.second).of(t2)
    end

    it "has no lifetime cap on pr_comment workflows — watermark is the safety" do
      # Many succeeded pr_comment workflows already; the watermark is
      # the only thing keeping the same comment from triggering more.
      10.times { Workflow.create!(job: job, trigger_kind: "pr_comment", state: "succeeded") }
      stub_issue_comments([
        { id: 1, body: "more feedback", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)
    end

    it "skips when an active pr_comment Workflow is already pending" do
      workflow = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "queued")
      attach_work_unit(workflow, state: "queued")
      stub_issue_comments([
        { id: 1, body: "more feedback", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }
    end

    it "is a no-op when there are no new comments" do
      stub_issue_comments([])
      stub_review_comments([])
      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.count }
    end

    it "does not enqueue a workflow when the classifier returns non-actionable for all new comments" do
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: false, reason: "just praise", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "LGTM!", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }
    end

    it "does not call the provider classifier or enqueue feedback for Syrus coverage report comments" do
      stub_issue_comments([
        { id: 1,
          body: "<!-- syrus-coverage -->\n## Test Coverage Report\n\nLines: 91%",
          user: { login: "operator" },
          created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      workflow_count = job.workflows.where(trigger_kind: "pr_comment").count
      expect {
        described_class.perform_now(job.id)
      }.to change { PrReviewComment.count }.by(1)

      expect(job.workflows.where(trigger_kind: "pr_comment").count).to eq(workflow_count)
      expect(PrCommentClassifier).not_to have_received(:call)
      record = PrReviewComment.last
      expect(record.actionable).to be false
      expect(record.body).to include("<!-- syrus-coverage -->")
      expect(job.reload.last_seen_comment_at).to be_nil
    end

    it "classifies a foreign comment that contains a Syrus report marker" do
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: false, reason: "quoted report", error: nil)
      )
      stub_issue_comments([
        { id: 1,
          body: "<!-- syrus-coverage -->\nPlease explain this report",
          user: { login: "reviewer" },
          created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(job.id)

      expect(PrCommentClassifier).to have_received(:call).with(hash_including(
        body: include("<!-- syrus-coverage -->"),
        user: user,
        agent_provider: job.agent_provider
      ))
    end

    it "does not classify an authored dependency audit report comment" do
      stub_issue_comments([
        { id: 1,
          body: "#{DependencyAuditReport::PrCommentFormatter::MARKER}\n## Dependency Vulnerability Scan",
          user: { login: "operator" },
          created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(job.id)

      expect(PrCommentClassifier).not_to have_received(:call)
      expect(PrReviewComment.last.actionable).to be false
    end

    it "still stores a PrReviewComment record for non-actionable comments" do
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: false, reason: "praise", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "LGTM!", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { PrReviewComment.count }.by(1)

      record = PrReviewComment.last
      expect(record.actionable).to be false
      expect(record.attributed_to).to eq("member")
      expect(record.actioned_at).to be_nil
    end

    it "creates PrReviewComment records and marks qualifying ones as handling active when workflow is triggered" do
      stub_issue_comments([
        { id: 1, body: "Please fix the typo", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { PrReviewComment.count }.by(1)
        .and change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      record = PrReviewComment.last
      expect(record.actioned_at).to be_nil
      expect(record.actioned_by).to eq("auto_poll")
      expect(record.handling_state).to eq("active")
      expect(record.handling_workflow).to eq(job.workflows.where(trigger_kind: "pr_comment").last)
    end

    it "does not enqueue workflow for external actionable comments when feedback_policy is confirm" do
      repository.update!(feedback_policy: "confirm")
      stub_issue_comments([
        { id: 1, body: "Please add more tests", user: { login: "outsider" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }

      record = PrReviewComment.last
      expect(record.attributed_to).to eq("external")
      expect(record.actionable).to be true
      expect(record.actioned_at).to be_nil
    end

    it "always enqueues workflow for job owner's actionable comments regardless of feedback_policy" do
      repository.update!(feedback_policy: "confirm")
      user.update!(github_handle: "op-dev")
      stub_issue_comments([
        { id: 1, body: "Change the algorithm", user: { login: "op-dev" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)
    end

    it "sets pr_type to direct for a standard PR on the repository" do
      stub_issue_comments([
        { id: 1, body: "Refactor this", user: { login: "reviewer" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(job.id)

      record = PrReviewComment.last
      expect(record.pr_type).to eq("direct")
    end

    it "sets pr_type to upstream when pr_repository_id differs from repository_id" do
      other_repo = Factories.repository(user: user, owner: "upstream-org", name: "upstream-widgets")
      job.update!(pr_repository_id: other_repo.id)

      stub_request(:get, "https://api.github.com/repos/upstream-org/#{other_repo.name}/pulls/7")
        .with(query: hash_including({}))
        .to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { number: 7, state: "open", merged: false, labels: [],
                  head: { sha: "deadbeef0000000000000000000000000000beef", ref: "syrus/branch" } }.to_json
        )
      stub_request(:get, "https://api.github.com/repos/upstream-org/#{other_repo.name}/pulls/7/reviews")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, "https://api.github.com/repos/upstream-org/#{other_repo.name}/issues/7/comments")
        .with(query: hash_including({}))
        .to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: [ { id: 1, body: "Fix this", user: { login: "reviewer" }, created_at: t1.iso8601 } ].to_json
        )
      stub_request(:get, "https://api.github.com/repos/upstream-org/#{other_repo.name}/pulls/7/comments")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{api\.github\.com/repos/upstream-org/#{other_repo.name}/commits/.*/check-runs})
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { total_count: 0, check_runs: [] }.to_json)

      described_class.perform_now(job.id)

      record = PrReviewComment.last
      expect(record&.pr_type).to eq("upstream")
    end
  end

  describe "ci_failure dispatch" do
    let(:sha) { "abc1234567890000000000000000000000000000" }
    let(:base_sha) { "base123456789000000000000000000000000000" }

    before do
      stub_pr(head_sha: sha, base_sha: base_sha)
      stub_reviews([])
      stub_issue_comments([])
      stub_review_comments([])
      repository.update!(
        last_health_checked_sha: base_sha,
        last_ci_evaluated_sha: base_sha,
        last_graded_sha: base_sha,
        ci_health: "healthy",
        grader_health: "healthy"
      )
      allow_any_instance_of(RepositoryBareClone).to receive(:sync!).and_return(true)
      allow_any_instance_of(RepositoryBareClone).to receive(:commits_behind).and_return(0)
      job.update!(state: "implemented")
      job.approve!(via: "operator")
    end

    it "does not dispatch automatic repair when repository CI repair is disabled but still updates the check cache" do
      repository.update!(ci_repair_enabled: false)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.reload).to have_attributes(pr_checks_sha: sha, pr_checks_state: "failing")
    end

    it "dispatches automatic repair when repository CI repair is enabled" do
      repository.update!(ci_repair_enabled: true)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
    end

    it "retries only the check-cache write and dispatches one CI reaction" do
      repository.update!(ci_repair_enabled: true)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])
      attempts = 0
      allow(PollingPersistenceRetry).to receive(:sleep)
      allow_any_instance_of(Job).to receive(:update_columns).and_wrap_original do |original, *args|
        next original.call(*args) unless original.receiver.id == job.id && args.first.key?(:pr_checks_sha)

        attempts += 1
        raise ActiveRecord::LockWaitTimeout, "lock wait timed out" if attempts == 1

        original.call(*args)
      end

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      expect(attempts).to be > 1
      expect(a_request(:get, %r{/commits/#{sha}/check-runs})).to have_been_made.once
      expect(job.reload).to have_attributes(pr_checks_sha: sha, pr_checks_state: "failing")
    end

    it "schedules a catch-up when check-cache retries are exhausted" do
      repository.update!(ci_repair_enabled: true)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])
      attempts = 0
      allow(PollingPersistenceRetry).to receive(:sleep)
      messages = []
      allow(Rails.logger).to receive(:warn) { |message| messages << message }
      allow_any_instance_of(Job).to receive(:update_columns).and_wrap_original do |original, *args|
        next original.call(*args) unless original.receiver.id == job.id && args.first.key?(:pr_checks_sha)

        attempts += 1
        raise ActiveRecord::LockWaitTimeout, "lock wait timed out"
      end

      workflow_count = job.workflows.where(trigger_kind: "ci_failure").count
      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(described_class).with(job.id)

      expect(attempts).to be > 1
      expect(job.workflows.where(trigger_kind: "ci_failure").count).to eq(workflow_count)
      expect(a_request(:get, %r{/commits/#{sha}/check-runs})).to have_been_made.once
      expect(job.reload.pr_checks_checked_at).to be_nil
      expect(messages.filter_map { |message| parse_warning(message) }).to include(
        include(
          "event" => "github_polling_persistence_catch_up_scheduled",
          "boundary" => "pr_checks",
          "job_id" => job.id,
          "repository_id" => repository.id,
          "pr_number" => 7
        )
      )
    end

    it "lets a manual poll dispatch repair when repository CI repair is disabled" do
      repository.update!(ci_repair_enabled: false)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id, manual: true)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      expect(job.workflows.where(trigger_kind: "ci_failure").last.artifact("manual_ci_repair")).to include("source" => "manual_poll")
    end

    # Regression: an unhealthy base suppressed CI repair outright, so one broken
    # check on main silently disabled repair for every Job in the fleet. A check
    # that passes on the base and fails here belongs to this branch and is
    # repairable whatever else is broken upstream.
    context "when the base is unhealthy" do
      before do
        repository.update!(
          main_branch_health_enabled: true,
          last_health_checked_sha: "older",
          ci_health: "broken",
          grader_health: "broken"
        )
        MainBranchHealth::HealthCheck.create!(
          repository: repository, sha: base_sha, checked_at: Time.current, source: "ci_poll",
          ci_health: "broken", grader_health: "broken",
          ci_failed_checks: [ { "name" => "rspec" }, { "name" => "e2e" } ]
        )
      end

      it "repairs a check that fails only on this PR" do
        stub_check_runs(sha, [
          { name: "rspec", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/200", output: { summary: "inherited" } },
          { name: "react", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/201", output: { summary: "1 failing test" } }
        ])

        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
      end

      it "hands the repair only the checks that fail here, not the inherited ones" do
        stub_check_runs(sha, [
          { name: "rspec", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/200", output: { summary: "inherited" } },
          { name: "react", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/201", output: { summary: "1 failing test" } }
        ])

        described_class.perform_now(job.id)

        names = Array(job.workflows.where(trigger_kind: "ci_failure").last.artifact("failed_checks"))
          .map { |check| check["name"] || check[:name] }
        expect(names).to include("react")
        expect(names).not_to include("rspec")
      end

      it "still suppresses repair when every failure is inherited" do
        stub_check_runs(sha, [
          { name: "rspec", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/200", output: { summary: "inherited" } },
          { name: "e2e", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/202", output: { summary: "inherited" } }
        ])

        expect {
          described_class.perform_now(job.id)
        }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
      end
    end

    # Regression: a stacked child's base is its parent's PR branch, and health
    # is only ever recorded for the default branch, so the base was never
    # "known healthy" and the child's own CI failures were never repaired.
    # The parent's settled check snapshot at that exact base is the evidence.
    context "when the PR is stacked on a parent PR" do
      let!(:parent) do
        Factories.job_record(
          repository: repository, issue_number: 41, state: "approved",
          pr_number: 41, branch_name: "syrus/parent",
          pr_checks_sha: base_sha, pr_checks_state: "unknown", pr_checks_failing_names: []
        )
      end

      before do
        repository.update!(main_branch_health_enabled: true)
        job.update!(parent_job: parent)
        stub_check_runs(sha, [
          { name: "checks", status: "completed", conclusion: "failure",
            html_url: "https://github.com/acme/widgets/runs/300", output: { summary: "bundle install failed" } }
        ])
      end

      it "repairs the child's failure when the parent's checks are clean at the base" do
        expect(job.effective_base_branch).to eq("syrus/parent")

        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
      end

      it "still suppresses repair when the parent fails the same check" do
        parent.update!(pr_checks_state: "failing", pr_checks_failing_names: [ "checks" ])

        expect {
          described_class.perform_now(job.id)
        }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
      end
    end

    it "instantiates a CiFailure workflow with failed_checks + head_sha as artifacts" do
      rspec_log = Rails.root.join("spec/fixtures/ci_logs/rspec_failure.log").read
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100",
          output: { summary: "RSpec: 2 examples, 1 failure (greet_spec.rb:14)", text: rspec_log } },
        { name: "lint", status: "completed", conclusion: "success",
          html_url: "https://github.com/acme/widgets/runs/101", output: { summary: "0 issues" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      failed = wf.artifact("failed_checks")
      expect(failed.size).to eq(1)
      # serialize_comment turns symbol-keyed hashes into string-keyed
      # ones; failed_checks comes through as the GithubClient-shaped
      # hash with symbol keys (we don't translate them — the Steps::
      # AnalyzeAndFix handler reads them as-is). Tolerate both.
      first = failed.first.to_h.transform_keys(&:to_s)
      context = first["error_context"].to_h.transform_keys(&:to_s)
      expect(first["name"]).to eq("test")
      expect(first["conclusion"]).to eq("failure")
      expect(first).not_to have_key("log")
      expect(context["parser"]).to eq("rspec")
      expect(context["error_summary"]).to eq("12 examples, 1 failure")
      expect(context["failing_tests"]).to include("GreetingHelper#greet returns the user's name")
      expect(context["error_block"]).not_to include("................................................................")
      expect(context["full_log_url"]).to eq("https://github.com/acme/widgets/runs/100")
      expect(wf.artifact("head_sha")).to eq(sha)
      expect(wf.artifact("base_sha")).to eq(base_sha)
      expect(job.reload.last_ci_handled_sha).to eq(sha)
    end

    it "persists mapped target context and records skipped-target CI failures as workflow warnings" do
      stub_check_runs(sha, [
        { name: "Backend CI", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100", output: { summary: "Backend failed" } }
      ])
      target_context = {
        "target_label" => "//:backend",
        "target_kind" => "repo_check",
        "project_id" => "web",
        "source_scope" => [ "app/**/*.rb" ],
        "dependencies" => [ "//:shared" ],
        "suggested_fixes" => [ "Add an explicit `deps:` edge to //:backend." ]
      }
      missed_edge = {
        "head_sha" => sha,
        "check_name" => "Backend CI",
        "check_conclusion" => "failure",
        "check_url" => "https://github.com/acme/widgets/runs/100",
        "target_label" => "//:backend",
        "project_id" => "web",
        "source_scope" => [ "app/**/*.rb" ],
        "dependencies" => [ "//:shared" ],
        "selection_reason" => "no matching files changed",
        "suggested_fixes" => target_context["suggested_fixes"],
        "dedupe_key" => "#{job.id}:#{sha}:Backend CI://:backend"
      }
      allow(CiRepair::TargetContext).to receive(:call).and_return(
        CiRepair::TargetContext::Result.new(
          failed_checks: [
            {
              "name" => "Backend CI",
              "status" => "completed",
              "conclusion" => "failure",
              "html_url" => "https://github.com/acme/widgets/runs/100",
              "summary" => "Backend failed",
              "error_context" => { "parser" => "github_summary", "error_summary" => "Backend failed" },
              "target_context" => target_context
            }
          ],
          missed_edges: [ missed_edge ]
        )
      )

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
        .and change { WorkflowWarning.where(kind: "ci_failed_skipped_target").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      expect(wf.artifact("failed_checks").first).to include("target_context" => target_context)
      warning = WorkflowWarning.where(kind: "ci_failed_skipped_target").last
      expect(warning.workflow).to eq(wf)
      expect(warning.evidence).to include(
        "check_name" => "Backend CI",
        "target_label" => "//:backend",
        "selection_reason" => "no matching files changed"
      )
      expect(warning.suggested_prompt).to include("add the missing dependency edge")
    end

    it "does not enqueue a ci_failure workflow while a conflicting pr_comment workflow already owns the job" do
      # `pending_ci_failure_run?` only checks for an active
      # "ci_failure" unit, so it misses a conflicting pr_comment workflow
      # already holding the job's lock. WorkUnits::Launcher must still
      # refuse to materialize a second Workflow for the same job.
      WorkUnits::Launcher.instantiate(kind: "pr_comment", job: job)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.reload.last_ci_handled_sha).to be_nil
    end

    it "fetches GitHub Actions job logs before parsing CI repair diagnostics" do
      actions_log = Rails.root.join("spec/fixtures/ci_logs/rspec_failure.log").read
      stub_check_runs(sha, [
        { name: "rspec", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/actions/runs/99/job/123",
          output: { summary: nil, text: nil } }
      ])
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/123")
        .with(query: hash_including({}))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            id: 123,
            name: "rspec",
            status: "completed",
            conclusion: "failure",
            steps: [
              { name: "Run RSpec", status: "completed", conclusion: "failure" }
            ]
          }.to_json
        )
      log_stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/123/logs")
        .to_return(status: 200, headers: { "Content-Type" => "text/plain" }, body: actions_log)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      context = wf.artifact("failed_checks").first["error_context"]
      expect(context["parser"]).to eq("rspec")
      expect(context["failing_tests"]).to include("GreetingHelper#greet returns the user's name")
      expect(log_stub).to have_been_requested
    end

    it "does not spend an agentic CI repair when failed checks have no log or summary diagnostics" do
      stub_check_runs(sha, [
        { name: "rspec", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100",
          output: { summary: nil, text: nil } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.reload.last_ci_handled_sha).to be_nil
      expect(job.landing_failure_reason).to eq("CI failure diagnostics unavailable for #{sha[0, 7]}")
    end

    # Regression: a private repository's Actions jobs 403 when the GitHub App
    # lacks "Actions: read" (public ones are readable regardless), and the
    # skip reason gave no hint that a permission was the cause.
    it "names the missing Actions permission when GitHub refuses the job" do
      stub_check_runs(sha, [
        { name: "rspec", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/actions/runs/99/job/123",
          output: { summary: nil, text: nil } }
      ])
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/123")
        .with(query: hash_including({}))
        .to_return(
          status: 403,
          headers: { "Content-Type" => "application/json" },
          body: { message: "Resource not accessible by integration" }.to_json
        )

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.reload.landing_failure_reason).to eq(
        "CI failure diagnostics unavailable for #{sha[0, 7]}: " \
        "GitHub refused access to the Actions logs; grant the GitHub App \"Actions: read\""
      )
    end

    it "dispatches a rebase instead of CI repair when the PR is behind its base" do
      allow_any_instance_of(RepositoryBareClone).to receive(:commits_behind).and_return(3)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

      expect(job.workflows.where(trigger_kind: "ci_failure").count).to eq(0)
      expect(job.reload.last_ci_handled_sha).to be_nil
      expect(job.commits_behind_base).to eq(3)
    end

    it "does not dispatch CI repair until the base SHA has known healthy main-branch evidence" do
      repository.update!(
        main_branch_health_enabled: true,
        last_health_checked_sha: "older",
        last_ci_evaluated_sha: "older",
        last_graded_sha: "older"
      )
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(PollMainBranchHealthJob).with(repository.id)

      expect(job.workflows.where(trigger_kind: "ci_failure").count).to eq(0)
    end

    it "dispatches CI repair without known base health when main health checking is disabled" do
      repository.update!(
        main_branch_health_enabled: false,
        last_health_checked_sha: "older",
        last_ci_evaluated_sha: "older",
        last_graded_sha: "older"
      )
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      expect(wf.artifact("base_sha")).to eq(base_sha)
      expect(job.reload.last_ci_handled_sha).to eq(sha)
    end

    it "does not run parallel autonomous CI repairs for the same repository base SHA" do
      other = Factories.job_record(repository: repository, issue_number: 43, state: "approved")
      workflow = Workflow.create!(job: other, trigger_kind: "ci_failure", state: "running", artifacts: { "base_sha" => base_sha })
      intent = WorkIntent.create!(
        kind: "ci_failure",
        state: "requested",
        repository: repository,
        scope_type: "job",
        scope_id: other.id
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "ci_failure",
        state: "running",
        repository: repository,
        scope_type: "job",
        scope_id: other.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: other, role: "primary")
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "does not let a blocked CI repair suppress a new repair for the same base" do
      other = Factories.job_record(repository: repository, issue_number: 44, state: "approved")
      workflow = Workflow.create!(job: other, trigger_kind: "ci_failure", state: "blocked", artifacts: { "base_sha" => base_sha })
      intent = WorkIntent.create!(
        kind: "ci_failure",
        state: "requested",
        repository: repository,
        scope_type: "job",
        scope_id: other.id
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "ci_failure",
        state: "blocked",
        blocked_reason: "preempted",
        repository: repository,
        scope_type: "job",
        scope_id: other.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: other, role: "primary")
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
    end

    it "defers autonomous CI repair for approved Epic children to the merge train when checks do not gate landing" do
      repository.update!(pr_check_gate: "none")
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      job.update!(epic: epic)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.reload.last_ci_handled_sha).to be_nil
    end

    # Regression: under the PR-check gate the merge train refuses to start
    # while a member's checks are red, so deferring the member's repair to
    # that train deadlocked the Epic. The Job repairs its own CI instead.
    %w[all own_only].each do |gate|
      it "repairs an approved Epic child's CI itself when checks gate landing (#{gate})" do
        repository.update!(pr_check_gate: gate)
        epic = Factories.epic(user: user, repository: repository, state: "in_progress")
        job.update!(epic: epic)
        stub_check_runs(sha, [
          { name: "test", status: "completed", conclusion: "failure",
            html_url: "u", output: { summary: "fail" } }
        ])

        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
      end
    end

    it "suppresses duplicate CI repairs from WorkIntent payload artifacts when Workflow artifacts are missing" do
      other = Factories.job_record(repository: repository, issue_number: 43, state: "approved")
      workflow = Workflow.create!(job: other, trigger_kind: "ci_failure", state: "running", artifacts: {})
      intent = WorkIntent.create!(
        kind: "ci_failure",
        state: "requested",
        repository: repository,
        scope_type: "job",
        scope_id: other.id,
        payload_artifacts: { "base_sha" => base_sha, "head_sha" => "other-head" }
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "ci_failure",
        state: "running",
        repository: repository,
        scope_type: "job",
        scope_id: other.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: other, role: "primary")
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "uses an explicitly selected agent provider for CI-failure workflows" do
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100",
          output: { summary: "RSpec failed" } }
      ])

      expect {
        described_class.perform_now(job.id, manual: true, agent_provider: "codex")
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      expect(wf.agent_provider).to eq("codex")
      expect(wf.first_step.runs.last.agent_provider).to eq("codex")
    end

    it "is a no-op when all checks are passing" do
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "success",
          html_url: "u", output: { summary: "ok" } }
      ])
      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "records target health from passing CI checks without enqueueing CI repair" do
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "success",
          html_url: "u", output: { summary: "ok" } }
      ])
      Dir.mktmpdir("ci-target") do |dir|
        File.write(File.join(dir, ".syrus.yml"), <<~YAML)
          targets:
            - name: backend
              kind: repo_check
              run: bin/check-backend
              ci_checks: ["test"]
        YAML
        # Supply the local checkout instead of fetching a Git archive.
        graph = TargetGraph::Compiler.compile(dir)
        allow(TargetHealthCiCheckRecorder).to receive(:record!).and_wrap_original do |original, **options|
          original.call(**options, graph: graph, workspace_path: dir)
        end

        expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
      end

      health = TargetHealthRecord.find_by!(repository: repository, commit_sha: sha, target_label: "//:backend")
      expect(health.status).to eq("passed")
      expect(health.metadata).to include("check_name" => "test", "check_conclusion" => "success")
    end

    it "keeps polling non-CI feedback when check-runs hit a transient network failure" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/#{sha}/check-runs")
        .with(query: hash_including({}))
        .to_raise(Faraday::ConnectionFailed.new("end of file reached"))

      expect {
        described_class.perform_now(job.id)
      }.not_to raise_error
      expect(job.workflows.where(trigger_kind: "ci_failure")).to be_empty
      expect(job.reload.pr_checks_checked_at).to be_nil
    end

    it "is a no-op when checks are still in_progress (don't act on partial state)" do
      stub_check_runs(sha, [
        { name: "test", status: "in_progress", conclusion: nil,
          html_url: "u", output: { summary: nil } }
      ])
      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "defers CI repair for unapproved jobs while still caching check state" do
      job.unapprove!
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      job.reload
      expect(job.pr_checks_sha).to eq(sha)
      expect(job.pr_checks_state).to eq("failing")
      expect(job.last_ci_handled_sha).to be_nil
    end

    it "does not start a CI repair workflow for GitHub Actions setup outages" do
      stub_check_runs(sha, [
        { name: "react", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/actions/runs/99/job/123",
          output: { summary: nil, text: nil } }
      ])
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/123")
        .with(query: hash_including({}))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            id: 123,
            name: "react",
            status: "completed",
            conclusion: "failure",
            steps: [
              { name: "Set up job", status: "completed", conclusion: "failure" }
            ]
          }.to_json
        )

      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.reload.last_ci_handled_sha).to be_nil
      expect(job.landing_failure_reason).to eq("CI infrastructure failed before repository tests ran on #{sha[0, 7]}")
    end

    it "doesn't re-react to the same head SHA twice" do
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])
      job.update!(last_ci_handled_sha: sha)

      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "detects a successful no-op ci_failure workflow and suppresses automatic retries for the same SHA" do
      prior = Workflow.create!(
        job: job,
        trigger_kind: "ci_failure",
        state: "succeeded",
        artifacts: { "head_sha" => sha },
        finished_at: 5.minutes.ago
      )
      job.update!(last_ci_handled_sha: sha)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100", output: { summary: "still failing" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      prior.reload
      expect(prior.artifact("no_effective_ci_repair")).to include(
        "head_sha" => sha,
        "checks_state" => "failing",
        "failed_checks" => [ include("name" => "test", "html_url" => "https://github.com/acme/widgets/runs/100") ]
      )
      expect(job.reload.landing_failure_reason).to start_with(PollPullRequestJob::NO_EFFECTIVE_CI_REPAIR_REASON)
      expect(job.last_ci_handled_sha).to eq(sha)
    end

    it "records operator-visible state when a no-op ci_failure repair hits the rolling cap" do
      prior = Workflow.create!(
        job: job,
        trigger_kind: "ci_failure",
        state: "succeeded",
        artifacts: { "head_sha" => sha },
        created_at: 30.minutes.ago,
        finished_at: 25.minutes.ago
      )
      2.times { Workflow.create!(job: job, trigger_kind: "ci_failure", state: "succeeded", created_at: 20.minutes.ago) }
      job.update!(last_ci_handled_sha: sha)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "https://github.com/acme/widgets/runs/100", output: { summary: "still failing" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(prior.reload.artifact("no_effective_ci_repair")).to include("head_sha" => sha, "checks_state" => "failing")
      expect(job.reload.last_ci_handled_sha).to eq(sha)
      expect(job.landing_failure_reason).to start_with(PollPullRequestJob::NO_EFFECTIVE_CI_REPAIR_REASON)
    end

    it "skips when an active ci_failure Workflow is already pending" do
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "queued")
      attach_work_unit(workflow, state: "queued")
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])
      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "does not create a ci_failure workflow while the job is already landing" do
      job.update!(state: "landing")
      Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
      expect(job.reload.last_ci_handled_sha).to be_nil
    end

    it "does not create a ci_failure workflow while a CI-blocking WorkUnit owns the job" do
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
      intent = WorkIntent.create!(
        kind: "auto_merge",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "auto_merge",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
      expect(job.reload.last_ci_handled_sha).to be_nil
    end

    it "respects the cap (3 ci_failure workflows in the last 24h)" do
      3.times { Workflow.create!(job: job, trigger_kind: "ci_failure", state: "succeeded", created_at: 30.minutes.ago) }
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])
      expect { described_class.perform_now(job.id) }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
    end

    it "ignores ci_failure workflows older than the rolling window (cap recovers)" do
      # 3 stale workflows from way back — should not count toward the cap
      3.times { Workflow.create!(job: job, trigger_kind: "ci_failure", state: "succeeded", created_at: 2.days.ago) }
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])
      expect { described_class.perform_now(job.id) }
        .to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
    end

    it "manual: true bypasses the ci_failure cap (operator override)" do
      3.times { Workflow.create!(job: job, trigger_kind: "ci_failure", state: "succeeded") }
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])
      expect { described_class.perform_now(job.id, manual: true) }
        .to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
    end

    it "bypasses the autonomous ci_failure cap for main branch repair jobs" do
      repair_job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_number: nil,
        issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
        issue_body: "Fix broken main.",
        state: "implemented",
        branch_name: "syrus/main-repair",
        pr_number: 7
      )
      3.times { Workflow.create!(job: repair_job, trigger_kind: "ci_failure", state: "succeeded", created_at: 30.minutes.ago) }
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(repair_job.id)
      }.to change { repair_job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
        .and change { Run.count }.by(1)

      expect(repair_job.reload.last_ci_handled_sha).to eq(sha)
    end

    it "does not dispatch a ci_failure workflow while main is known-broken and configured to block work" do
      repository.update!(
        ci_health: "broken",
        landing_paused: true,
        main_branch_repair_blocks_work: true
      )
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])
      run_count = Run.count

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(Run.count).to eq(run_count)
      expect(job.reload.last_ci_handled_sha).to be_nil
    end

    it "does not treat an unrelated work-gate veto as a broken main branch" do
      unrelated = Syrus::Plugin::WorkPolicy::Veto.new(
        reason: :resource_safety,
        message: "Maintenance is in progress."
      )
      allow(WorkGates).to receive(:evaluate).and_return(WorkGates::Result.new(vetoes: [ unrelated ]))
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
    end

    it "dispatches ci_failure while main is known-broken when main repair does not block work" do
      repository.update!(
        ci_health: "broken",
        grader_health: "broken",
        landing_paused: true,
        main_branch_repair_blocks_work: false
      )
      MainBranchHealth::HealthCheck.create!(
        repository: repository,
        sha: base_sha,
        checked_at: 1.minute.ago,
        ci_health: "healthy",
        grader_health: "healthy",
        source: "ci_poll"
      )
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      expect(wf.artifact("base_sha")).to eq(base_sha)
      expect(job.reload.last_ci_handled_sha).to eq(sha)
    end

    it "dispatches ci_failure normally when landing_paused? is true but main health is not broken" do
      repository.update!(landing_paused: true)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      expect(job.reload.last_ci_handled_sha).to eq(sha)
    end

    it "still dispatches ci_failure for main branch repair jobs even while main is known-broken" do
      repair_job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_number: nil,
        issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
        issue_body: "Fix broken main.",
        state: "implemented",
        branch_name: "syrus/main-repair",
        pr_number: 7
      )
      repository.update!(ci_health: "broken", landing_paused: true)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(repair_job.id)
      }.to change { repair_job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      expect(repair_job.reload.last_ci_handled_sha).to eq(sha)
    end

    it "suppresses autonomous ci_failure workflows while the provider circuit is open" do
      decision = ProviderCircuitBreaker::Decision.new(
        provider: job.workflow_agent_provider,
        open: true,
        reason: "provider transient",
        retry_after: 5.minutes.from_now,
        failure_count: 5,
        job_count: 5,
        signature: "provider transient"
      )
      allow(ProviderCircuitBreaker).to receive(:call)
        .with(
          job.workflow_agent_provider,
          include_logs: false,
          user: job.user,
          provider_account: job.latest_workflow.provider_account
        )
        .and_return(decision)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure",
          html_url: "u", output: { summary: "fail" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }
      expect(job.reload.last_ci_handled_sha).to be_nil
    end

    it "treats timed_out / action_required / cancelled as failures, ignores neutral / skipped" do
      stub_check_runs(sha, [
        { name: "build",  status: "completed", conclusion: "timed_out",       html_url: "u1", output: { summary: "timed out at 30m" } },
        { name: "deploy", status: "completed", conclusion: "action_required", html_url: "u2", output: { summary: "approve required" } },
        { name: "snyk",   status: "completed", conclusion: "neutral",         html_url: "u3", output: { summary: "no issues" } },
        { name: "skipme", status: "completed", conclusion: "skipped",         html_url: "u4", output: { summary: nil } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)

      wf = job.workflows.where(trigger_kind: "ci_failure").last
      names = wf.artifact("failed_checks").map { |c| (c["name"] || c[:name]) }
      expect(names).to include("build", "deploy")
      expect(names).not_to include("snyk")
      expect(names).not_to include("skipme")
    end
  end

  describe "pr_checks_state caching" do
    let(:sha) { "cac1234567890000000000000000000000000000" }

    before do
      stub_pr(head_sha: sha)
      stub_reviews([])
      stub_issue_comments([])
      stub_review_comments([])
    end

    it "caches state as 'failing' when any check has a failed conclusion" do
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])

      described_class.perform_now(job.id)

      job.reload
      expect(job.pr_checks_sha).to eq(sha)
      expect(job.pr_checks_state).to eq("failing")
      expect(job.pr_checks_checked_at).to be_present
    end

    it "caches state as 'pending' when any check is still running" do
      stub_check_runs(sha, [
        { name: "test", status: "in_progress", conclusion: nil, html_url: "u", output: { summary: nil } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_state).to eq("pending")
    end

    it "caches state as 'passing' when all checks completed successfully" do
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "success", html_url: "u", output: { summary: "ok" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_state).to eq("passing")
    end

    it "caches state as 'unknown' when there are no check runs" do
      stub_check_runs(sha, [])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_state).to eq("unknown")
    end

    it "does not refetch fresh handled failing checks for the same SHA" do
      checked_at = 1.minute.ago
      job.update_columns(
        last_ci_handled_sha: sha,
        pr_checks_sha: sha,
        pr_checks_base_sha: "base000000000000000000000000000000000000",
        pr_checks_state: "failing",
        pr_checks_checked_at: checked_at,
        pr_checks_failing_names: [ "test" ]
      )

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_checked_at.to_i).to eq(checked_at.to_i)
      expect(WebMock).not_to have_requested(:get, "https://api.github.com/repos/acme/widgets/commits/#{sha}/check-runs")
    end

    it "does not rewrite fresh unchanged PR check cache rows" do
      checked_at = 1.minute.ago
      job.update_columns(
        pr_checks_sha: sha,
        pr_checks_base_sha: "base000000000000000000000000000000000000",
        pr_checks_state: "passing",
        pr_checks_checked_at: checked_at
      )
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "success", html_url: "u", output: { summary: "ok" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_checked_at.to_i).to eq(checked_at.to_i)
      expect(WebMock).not_to have_requested(:get, "https://api.github.com/repos/acme/widgets/commits/#{sha}/check-runs")
    end

    it "refreshes unchanged PR check cache rows after the minimum interval" do
      checked_at = 10.minutes.ago
      job.update_columns(pr_checks_sha: sha, pr_checks_state: "passing", pr_checks_checked_at: checked_at)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "success", html_url: "u", output: { summary: "ok" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_checked_at).to be > checked_at
    end

    it "updates the cache even when the ci_failure cap is reached" do
      3.times { Workflow.create!(job: job, trigger_kind: "ci_failure", state: "succeeded", created_at: 30.minutes.ago) }
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "failure", html_url: "u", output: { summary: "fail" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_state).to eq("failing")
    end

    it "stores pr_checks_sha matching the PR head SHA" do
      stub_check_runs(sha, [
        { name: "lint", status: "completed", conclusion: "success", html_url: "u", output: { summary: "clean" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_sha).to eq(sha)
    end

    it "stores the PR base SHA with the check snapshot" do
      base_sha = "basefeed00000000000000000000000000000000"
      stub_pr(head_sha: sha, base_sha: base_sha)
      stub_check_runs(sha, [
        { name: "lint", status: "completed", conclusion: "success", html_url: "u", output: { summary: "clean" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_base_sha).to eq(base_sha)
    end

    it "refreshes a fresh unchanged check row when the PR base changed" do
      old_base = "oldbase0000000000000000000000000000000000"
      new_base = "newbase0000000000000000000000000000000000"
      checked_at = 1.minute.ago
      job.update_columns(
        pr_checks_sha: sha,
        pr_checks_base_sha: old_base,
        pr_checks_state: "passing",
        pr_checks_checked_at: checked_at
      )
      stub_pr(head_sha: sha, base_sha: new_base)
      stub_check_runs(sha, [
        { name: "test", status: "completed", conclusion: "success", html_url: "u", output: { summary: "ok" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_base_sha).to eq(new_base)
      expect(job.pr_checks_checked_at).to be > checked_at
    end

    it "clears a stale no-effective repair marker when the PR head advances" do
      previous_sha = "bbb1234567890000000000000000000000000000"
      job.update!(
        pr_checks_sha: previous_sha,
        pr_checks_state: "failing",
        landing_failure_reason: "#{PollPullRequestJob::NO_EFFECTIVE_CI_REPAIR_REASON} on #{previous_sha[0, 7]}"
      )
      stub_check_runs(sha, [
        { name: "test", status: "in_progress", conclusion: nil, html_url: "u", output: { summary: nil } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.pr_checks_sha).to eq(sha)
      expect(job.pr_checks_state).to eq("pending")
      expect(job.landing_failure_reason).to be_nil
    end
  end

  describe "guards" do
    it "no-ops when the Job is already closed" do
      stub_pr  # Need it because before block doesn't always run for guards
      job.close_with_reason!("cancelled")
      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.runs.count }
      # PR fetch shouldn't even happen
      expect(WebMock).not_to have_requested(:get, pr_url)
    end

    it "no-ops when the Job has no PR yet" do
      stub_pr
      bare = Factories.job(repository: repository, issue_number: 99)
      expect {
        described_class.perform_now(bare.id)
      }.not_to change { bare.runs.count }
    end
  end

  describe "graceful degradation on GitHub API permission errors" do
    let(:check_runs_url) { "https://api.github.com/repos/acme/widgets/commits/deadbeef0000000000000000000000000000beef/check-runs" }

    before do
      stub_pr
      stub_reviews
    end

    it "records the user as gh_api_blocked when check-runs returns 403, and still processes new comments" do
      user.update!(github_handle: "reviewer")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_request(:get, check_runs_url).with(query: hash_including({})).to_return(
        status: 403,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Resource not accessible by personal access token", documentation_url: "https://docs.github.com" }.to_json
      )

      stub_issue_comments([
        { id: 1, body: "please fix the typo", user: { login: "reviewer" }, created_at: 1.minute.ago.iso8601 }
      ])
      stub_review_comments

      expect {
        described_class.perform_now(job.id)
      }.to change { user.reload.gh_api_blocked_at }.from(nil)
       .and change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)

      expect(user.reload.gh_api_blocked_reason).to include("check-runs")
      expect(user.reload.gh_api_blocked_reason).to include("Resource not accessible")
    end

    it "clears gh_api_blocked when the next poll's pull_request fetch succeeds" do
      user.mark_gh_api_blocked!("stale earlier failure")
      stub_request(:get, check_runs_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { total_count: 0, check_runs: [] }.to_json
      )
      stub_issue_comments
      stub_review_comments

      expect { described_class.perform_now(job.id) }
        .to change { user.reload.gh_api_blocked_at }.to(nil)
    end

    it "raises on a 403 from the pull_request fetch itself (whole poll is dead, banner explains)" do
      stub_request(:get, pr_url).with(query: hash_including({})).to_return(
        status: 403,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Resource not accessible by personal access token", documentation_url: "https://docs.github.com" }.to_json
      )

      expect { described_class.perform_now(job.id) }
        .to raise_error(Octokit::Forbidden)
      expect(user.reload).to be_gh_api_blocked
    end
  end

  describe "cross-fork PR polling" do
    let(:upstream) do
      Factories.repository(user: user, owner: "upstream-org", name: "widgets")
    end
    let(:fork_job) do
      j = Factories.job(repository: repository, issue_number: 55, pr_repository: upstream)
      j.update!(branch_name: "syrus/issue-55-#{j.id}", pr_number: 20)
      j
    end
    let(:upstream_slug) { "upstream-org/widgets" }
    let(:upstream_pr_url) { "https://api.github.com/repos/upstream-org/widgets/pulls/20" }
    let(:upstream_reviews_url) { "https://api.github.com/repos/upstream-org/widgets/pulls/20/reviews" }
    let(:upstream_issue_comments_url) { "https://api.github.com/repos/upstream-org/widgets/issues/20/comments" }
    let(:upstream_review_comments_url) { "https://api.github.com/repos/upstream-org/widgets/pulls/20/comments" }
    let(:upstream_delete_ref_url) do
      "https://api.github.com/repos/upstream-org/widgets/git/refs/heads/syrus/issue-55-#{fork_job.id}"
    end
    let(:fork_delete_ref_url) do
      "https://api.github.com/repos/acme/widgets/git/refs/heads/syrus/issue-55-#{fork_job.id}"
    end
    let(:fork_get_ref_url) do
      "https://api.github.com/repos/acme/widgets/git/refs/heads/syrus/issue-55-#{fork_job.id}"
    end

    before do
      stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { number: 20, state: "open", merged: false, labels: [],
                head: { sha: "abc123", ref: "syrus/issue-55-#{fork_job.id}" } }.to_json
      )
      stub_request(:get, upstream_reviews_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: [].to_json
      )
      stub_request(:get, upstream_issue_comments_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: [].to_json
      )
      stub_request(:get, upstream_review_comments_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: [].to_json
      )
      stub_request(:get, "https://api.github.com/repos/upstream-org/widgets/commits/abc123/check-runs")
        .with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { total_count: 0, check_runs: [] }.to_json
        )
      stub_request(:delete, /api\.github\.com\/repos\/.*\/git\/refs\/heads\//).to_return(
        status: 204, body: ""
      )
    end

    it "fetches the PR from the effective_pr_repository (upstream) slug" do
      upstream_pr_stub = stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { number: 20, state: "open", merged: false, labels: [],
                head: { sha: "abc123", ref: "syrus/issue-55-#{fork_job.id}" } }.to_json
      )

      described_class.perform_now(fork_job.id)

      expect(upstream_pr_stub).to have_been_requested
    end

    it "deletes the branch on the fork repo (not the upstream) after a cross-fork PR merges" do
      stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { number: 20, state: "closed", merged: true, labels: [],
                head: { sha: "abc123", ref: "syrus/issue-55-#{fork_job.id}" } }.to_json
      )
      fork_delete_stub = stub_request(:delete, fork_delete_ref_url).to_return(status: 204, body: "")
      upstream_delete_stub = stub_request(:delete, upstream_delete_ref_url).to_return(status: 204, body: "")
      stub_request(:get, fork_get_ref_url).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { ref: "refs/heads/#{fork_job.branch_name}", object: { sha: "abc123" } }.to_json
      )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
        .with(query: hash_including(state: "open"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      described_class.perform_now(fork_job.id)

      expect(fork_delete_stub).to have_been_requested
      expect(upstream_delete_stub).not_to have_been_requested
      expect(fork_job.reload.branch_deleted_at).to be_present
    end

    it "sets needs_attention and starts a grace period when the upstream PR is closed without merge (pr_closed)" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { number: 20, state: "closed", merged: false, labels: [],
                head: { sha: "abc123", ref: "syrus/issue-55-#{fork_job.id}" } }.to_json
      )

      described_class.perform_now(fork_job.id)

      fork_job.reload
      expect(fork_job.needs_attention).to be(true)
      expect(fork_job.needs_attention_reason).to eq("upstream_pr_closed")
      expect(fork_job.grace_period_expires_at).to be_present
      expect(fork_job.branch_deleted_at).to be_nil
    end

    it "deletes the fork branch when the upstream PR closes with no_changes" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("not_needed")
      stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { number: 20, state: "closed", merged: false, labels: [],
                head: { sha: "abc123", ref: "syrus/issue-55-#{fork_job.id}" } }.to_json
      )
      fork_delete_stub = stub_request(:delete, fork_delete_ref_url).to_return(status: 204, body: "")
      stub_request(:get, fork_get_ref_url).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { ref: "refs/heads/#{fork_job.branch_name}", object: { sha: "abc123" } }.to_json
      )

      described_class.perform_now(fork_job.id)

      expect(fork_delete_stub).to have_been_requested
      expect(fork_job.reload.branch_deleted_at).to be_present
    end

    it "does not immediately send upstream_pr_closed notification when the upstream PR closes without merge" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { number: 20, state: "closed", merged: false, labels: [],
                head: { sha: "abc123", ref: "syrus/issue-55-#{fork_job.id}" } }.to_json
      )

      expect {
        described_class.perform_now(fork_job.id)
      }.not_to change { user.notifications.where(kind: "upstream_pr_closed").count }

      fork_job.reload
      expect(fork_job.needs_attention).to be(true)
      expect(fork_job.needs_attention_reason).to eq("upstream_pr_closed")
    end

    it "does not send upstream_pr_closed notification for a normal non-fork job pr_closed" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)

      expect {
        described_class.perform_now(job.id)
      }.not_to change { user.notifications.where(kind: "upstream_pr_closed").count }
    end

    context "with two_person review policy and matching Syrus users" do
      let(:reviewer_user) { Factories.user(github_handle: "alice-dev") }

      before do
        repository.update!(review_policy: "two_person")
        fork_job.update!(owner_user: user)
        # Give job owner a JobApproval to simulate fork PR approval already recorded
        fork_job.job_approvals.find_or_create_by!(user: user)
      end

      it "creates a JobApproval for the matching Syrus user when an upstream PR review arrives" do
        reviewer_user  # trigger creation
        stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { number: 20, state: "open", merged: false, labels: [],
                  head: { sha: "abc123" } }.to_json
        )
        stub_request(:get, upstream_reviews_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: [ { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
                    user: { login: "alice-dev" } } ].to_json
        )
        stub_request(:get, upstream_issue_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, upstream_review_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, "https://api.github.com/repos/upstream-org/widgets/commits/abc123/check-runs")
          .with(query: hash_including({})).to_return(
            status: 200, headers: { "Content-Type" => "application/json" },
            body: { total_count: 0, check_runs: [] }.to_json
          )

        expect {
          described_class.perform_now(fork_job.id)
        }.to change { fork_job.job_approvals.count }.by(1)

        expect(fork_job.job_approvals.pluck(:user_id)).to include(reviewer_user.id)
      end

      it "approves the job when two_person policy is satisfied by GitHub reviews" do
        reviewer_user  # trigger creation
        fork_job.mark_implemented! if fork_job.may_mark_implemented?
        fork_job.update!(state: "implemented")

        stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { number: 20, state: "open", merged: false, labels: [],
                  head: { sha: "abc123" } }.to_json
        )
        stub_request(:get, upstream_reviews_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: [ { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
                    user: { login: "alice-dev" } } ].to_json
        )
        stub_request(:get, upstream_issue_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, upstream_review_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, "https://api.github.com/repos/upstream-org/widgets/commits/abc123/check-runs")
          .with(query: hash_including({})).to_return(
            status: 200, headers: { "Content-Type" => "application/json" },
            body: { total_count: 0, check_runs: [] }.to_json
          )

        described_class.perform_now(fork_job.id)

        expect(fork_job.reload.state).to eq("approved")
      end

      it "approves the job when two_person policy is satisfied while a chat_feedback workflow is active" do
        reviewer_user  # trigger creation
        fork_job.mark_implemented! if fork_job.may_mark_implemented?
        fork_job.update!(state: "implemented")
        workflow = Workflow.create!(job: fork_job, trigger_kind: "chat_feedback", state: "running")
        attach_work_unit(workflow, state: "running")

        stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { number: 20, state: "open", merged: false, labels: [],
                  head: { sha: "abc123" } }.to_json
        )
        stub_request(:get, upstream_reviews_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: [ { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
                    user: { login: "alice-dev" } } ].to_json
        )
        stub_request(:get, upstream_issue_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, upstream_review_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, "https://api.github.com/repos/upstream-org/widgets/commits/abc123/check-runs")
          .with(query: hash_including({})).to_return(
            status: 200, headers: { "Content-Type" => "application/json" },
            body: { total_count: 0, check_runs: [] }.to_json
          )

        described_class.perform_now(fork_job.id)

        expect(fork_job.reload.state).to eq("approved")
      end

      it "skips unrecognized GitHub reviewers (no matching Syrus user by github_handle)" do
        stub_request(:get, upstream_pr_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { number: 20, state: "open", merged: false, labels: [],
                  head: { sha: "abc123" } }.to_json
        )
        stub_request(:get, upstream_reviews_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: [ { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
                    user: { login: "unknown-ghuser" } } ].to_json
        )
        stub_request(:get, upstream_issue_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, upstream_review_comments_url).with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
        stub_request(:get, "https://api.github.com/repos/upstream-org/widgets/commits/abc123/check-runs")
          .with(query: hash_including({})).to_return(
            status: 200, headers: { "Content-Type" => "application/json" },
            body: { total_count: 0, check_runs: [] }.to_json
          )

        expect {
          described_class.perform_now(fork_job.id)
        }.not_to change { fork_job.job_approvals.count }
      end
    end
  end

  describe "review approval sync" do
    before do
      stub_pr
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
    end

    it "creates a JobApproval for a known Syrus user who left an APPROVED review" do
      reviewer = Factories.user(github_handle: "reviewer")
      submitted = 1.hour.ago
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: submitted.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          user: { login: "reviewer" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.job_approvals.count }.by(1)

      approval = job.job_approvals.find_by(user: reviewer)
      expect(approval).to be_present
      expect(approval.approved_at).to be_within(1.second).of(submitted)
    end

    it "creates JobApproval records for each Syrus user with an APPROVED review" do
      alice = Factories.user(github_handle: "alice")
      bob   = Factories.user(github_handle: "bob")
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 2.hours.ago.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          user: { login: "alice" } },
        { id: 2, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-2",
          user: { login: "bob" } }
      ])

      described_class.perform_now(job.id)

      expect(job.job_approvals.map(&:user)).to contain_exactly(alice, bob)
    end

    it "does not create a duplicate JobApproval when one already exists for the reviewer" do
      reviewer = Factories.user(github_handle: "reviewer")
      job.job_approvals.create!(user: reviewer, approved_at: 2.hours.ago)
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          user: { login: "reviewer" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.job_approvals.count }
    end

    it "falls back to the job owner for a reviewer with no Syrus account" do
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          user: { login: "outsider" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.to change { job.job_approvals.count }.by(1)

      expect(job.job_approvals.find_by(user: user)).to be_present
    end

    it "does not create a JobApproval for a dismissed review" do
      Factories.user(github_handle: "reviewer")
      stub_reviews([
        { id: 1, state: "DISMISSED", submitted_at: 1.hour.ago.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          user: { login: "reviewer" } }
      ])

      expect {
        described_class.perform_now(job.id)
      }.not_to change { JobApproval.count }
    end

    it "re-approves an implemented Job whose chat_feedback workflow is still queued or running" do
      user.update!(github_handle: "reviewer")
      job.update!(state: "implemented")
      workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running")
      attach_work_unit(workflow, state: "running")
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601,
          html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          user: { login: "reviewer" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload.state).to eq("approved")
    end
  end

  describe "branch deletion on merge" do
    let(:branch_name) { job.branch_name }
    let(:delete_ref_url) { "https://api.github.com/repos/acme/widgets/git/refs/heads/#{branch_name}" }
    let(:get_ref_url) { "https://api.github.com/repos/acme/widgets/git/refs/heads/#{branch_name}" }

    it "deletes the branch and stamps branch_deleted_at when the PR is merged" do
      stub_pr(state: "closed", merged: true)
      delete_stub = stub_request(:delete, delete_ref_url).to_return(status: 204, body: "")
      stub_request(:get, get_ref_url).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { ref: "refs/heads/#{branch_name}", object: { sha: "deadbeef0000000000000000000000000000beef" } }.to_json
      )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
        .with(query: hash_including(state: "open"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      described_class.perform_now(job.id)

      expect(delete_stub).to have_been_requested
      expect(job.reload.branch_deleted_at).to be_present
    end

    it "does not delete the branch for other close reasons" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)
      delete_stub = stub_request(:delete, delete_ref_url).to_return(status: 204, body: "")

      described_class.perform_now(job.id)

      expect(delete_stub).not_to have_been_requested
      expect(job.reload.branch_deleted_at).to be_nil
    end

    it "skips branch deletion when branch_name is absent" do
      job.update!(branch_name: nil)
      stub_pr(state: "closed", merged: true)
      delete_stub = stub_request(:delete, /git\/refs\/heads/).to_return(status: 204, body: "")

      described_class.perform_now(job.id)

      expect(delete_stub).not_to have_been_requested
    end
  end

  describe "upstream PR closed grace period" do
    it "does not close immediately when upstream PR is closed without merge" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)

      described_class.perform_now(job.id)

      expect(job.reload.state).not_to eq("closed")
    end

    it "sets needs_attention with upstream_pr_closed reason" do
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)

      described_class.perform_now(job.id)

      expect(job.reload.needs_attention?).to be true
      expect(job.reload.needs_attention_reason).to eq("upstream_pr_closed")
    end

    it "sets grace_period_expires_at based on the repository setting" do
      repository.update!(upstream_pr_grace_period_days: 3)
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)

      described_class.perform_now(job.id)

      expires = job.reload.grace_period_expires_at
      expect(expires).to be_present
      expect(expires).to be_within(5.minutes).of(3.days.from_now)
    end

    it "does not start a second grace period when already in one" do
      original_expires_at = 5.days.from_now
      job.update!(
        needs_attention: true,
        needs_attention_reason: "upstream_pr_closed",
        needs_attention_since: 2.days.ago,
        grace_period_expires_at: original_expires_at
      )
      allow(ClosedPullRequestResolution).to receive(:reason).and_return("pr_closed")
      stub_pr(state: "closed", merged: false)

      described_class.perform_now(job.id)

      expect(job.reload.grace_period_expires_at.to_i).to eq(original_expires_at.to_i)
    end

    it "clears needs_attention and grace period when the upstream PR is reopened" do
      job.update!(
        needs_attention: true,
        needs_attention_reason: "upstream_pr_closed",
        needs_attention_since: 2.days.ago,
        grace_period_expires_at: 5.days.from_now
      )
      stub_pr(state: "open")
      stub_reviews([])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      described_class.perform_now(job.id)

      expect(job.reload.needs_attention?).to be false
      expect(job.reload.grace_period_expires_at).to be_nil
    end
  end

  describe "a recorded GitHub-review approval" do
    let(:review_url) { "https://github.com/acme/widgets/pull/7#pullrequestreview-1" }

    def approve_from_github_review!
      job.update!(state: "implemented") unless job.implemented?
      job.approve!(via: "github_review", evidence: { "github_review_url" => review_url })
    end

    before do
      stub_issue_comments([])
      stub_review_comments([])
    end

    it "survives a rebase: a review of the pre-rebase head keeps the Job approved" do
      approve_from_github_review!
      stub_pr(head_sha: "rebased00000000000000000000000000000000")
      stub_check_runs("rebased00000000000000000000000000000000", [])
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601, commit_id: "deadbeef0000000000000000000000000000beef",
          author_association: "MEMBER", html_url: review_url, user: { login: "reviewer", type: "User" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload).to be_approved
      expect(job.approved_via).to eq("github_review")
    end

    # Recording and keeping a github_review approval read any human's
    # approval, but landing (AutoMergeGate) honours only a reviewer with
    # write access. An approval from someone without it approved the Job,
    # every landing failed "PR is not approved", and the next poll approved
    # it again (F169). All three readers now ask for write access.
    it "is not recorded from a reviewer without write access" do
      job.update!(state: "implemented")
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601, commit_id: "deadbeef0000000000000000000000000000beef",
          author_association: "CONTRIBUTOR", html_url: review_url, user: { login: "drive-by", type: "User" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload).to be_implemented
      expect(job.approved_via).to be_nil
    end

    it "is withdrawn once only a reviewer without write access still approves" do
      approve_from_github_review!
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601, commit_id: "deadbeef0000000000000000000000000000beef",
          author_association: "NONE", html_url: review_url, user: { login: "drive-by", type: "User" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload).to be_implemented
      expect(AutoMergeGate.recorded_github_review_approval?(job)).to be(false)
    end

    it "is withdrawn when the reviewer dismisses the review, without dismissing anything on GitHub" do
      approve_from_github_review!
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "DISMISSED", submitted_at: 1.hour.ago.iso8601, html_url: review_url, user: { login: "reviewer" } }
      ])
      dismissals = stub_request(:put, %r{/pulls/7/reviews/\d+/dismissals})

      described_class.perform_now(job.id)

      expect(job.reload).to be_implemented
      expect(job.approved_via).to be_nil
      expect(job.approval_withdrawn_at).to be_present
      expect(dismissals).not_to have_been_requested
    end

    it "is withdrawn when another reviewer requests changes, and is not re-approved from the older approval" do
      approve_from_github_review!
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 2.hours.ago.iso8601, html_url: review_url, user: { login: "reviewer" } },
        { id: 2, state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, html_url: nil, user: { login: "second-reviewer" } }
      ])

      described_class.perform_now(job.id)
      expect(job.reload).to be_implemented

      described_class.perform_now(job.id)
      expect(job.reload).to be_implemented
      expect(job.needs_attention_reason).to eq("upstream_pr_changes_requested")
    end

    it "stops an active landing when its approval is withdrawn" do
      approve_from_github_review!
      job.start_landing!
      landing = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
      landing.update_columns(state: "running", started_at: 1.minute.ago)
      landing.work_unit.update_columns(state: "running")
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "DISMISSED", submitted_at: 1.hour.ago.iso8601, html_url: review_url, user: { login: "reviewer" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload).to be_implemented
      expect(landing.reload).to be_cancelled
    end

    it "keeps an operator approval when a reviewer requests changes (the landing queue holds it instead)" do
      job.update!(state: "implemented")
      job.approve!(via: "operator")
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, html_url: nil, user: { login: "reviewer" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload).to be_approved
      expect(job.approved_via).to eq("operator")
    end

    it "never approves an implemented Job from a bot's review" do
      job.update!(state: "implemented")
      stub_pr
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])
      stub_reviews([
        { id: 1, state: "APPROVED", author_association: "MEMBER", submitted_at: 1.hour.ago.iso8601, html_url: review_url,
          user: { login: "syrus-app[bot]", type: "Bot" } }
      ])

      described_class.perform_now(job.id)

      expect(job.reload).to be_implemented
      expect(job.job_approvals).to be_empty
    end
  end

  describe "CHANGES_REQUESTED reviews" do
    it "sets needs_attention when reviewer's latest review is CHANGES_REQUESTED" do
      stub_pr
      stub_reviews([
        { state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, html_url: nil, user: { login: "reviewer1" } }
      ])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      described_class.perform_now(job.id)

      expect(job.reload.needs_attention?).to be true
      expect(job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
    end

    it "clears needs_attention when CHANGES_REQUESTED is resolved by APPROVED" do
      job.update!(
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        needs_attention_since: 1.hour.ago
      )
      stub_pr
      stub_reviews([
        { state: "APPROVED", author_association: "MEMBER", submitted_at: 30.minutes.ago.iso8601, html_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-99", user: { login: "reviewer1" } }
      ])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      described_class.perform_now(job.id)

      expect(job.reload.needs_attention?).to be false
    end

    it "preserves unapplied chat feedback attention when no review requests changes" do
      job.update!(
        needs_attention: true,
        needs_attention_reason: Job::UNAPPLIED_FEEDBACK_ATTENTION_REASON,
        needs_attention_since: 1.hour.ago
      )
      stub_pr
      stub_reviews([])
      stub_issue_comments([])
      stub_review_comments([])
      stub_check_runs("deadbeef0000000000000000000000000000beef", [])

      described_class.perform_now(job.id)

      expect(job.reload).to have_attributes(
        needs_attention: true,
        needs_attention_reason: Job::UNAPPLIED_FEEDBACK_ATTENTION_REASON
      )
    end

    it "excludes auto-merge jobs from the landing queue when CHANGES_REQUESTED is outstanding" do
      repository.update!(auto_merge_enabled: true)
      job.update!(needs_attention: true, needs_attention_reason: "upstream_pr_changes_requested")
      job.mark_implemented! if job.may_mark_implemented?
      job.save!
      job.approve!(via: "operator") if job.may_approve?
      job.save!

      entry = LandingQueueProcessor.entries(Job.where(id: job.id)).first
      expect(entry).to be_nil
    end
  end
end
