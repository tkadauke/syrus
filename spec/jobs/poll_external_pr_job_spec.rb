require "rails_helper"

RSpec.describe PollExternalPrJob, :ci_only do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  # An open Job whose issue was preempted: external_pr_number set, no Syrus PR.
  let(:job) do
    j = Factories.job(repository: repository, issue_number: 42)
    # Stub the auto-created initial Run so the Job stays open without a real run.
    j.initial_run.tap { |r| r.start!; r.succeed!; r.save! }
    j.update!(external_pr_number: 9)
    j
  end

  let(:slug) { "acme/widgets" }
  let(:external_pr_url) { "https://api.github.com/repos/acme/widgets/pulls/9" }

  def stub_external_pr(state: "open", merged: false, merge_commit_sha: nil, head_sha: nil)
    body = { number: 9, state: state, merged: merged }
    body[:merge_commit_sha] = merge_commit_sha if merge_commit_sha
    body[:head] = { sha: head_sha } if head_sha
    stub_request(:get, external_pr_url).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: body.to_json
    )
  end

  let(:issue_comments_url) { "https://api.github.com/repos/acme/widgets/issues/9/comments" }
  let(:review_comments_url) { "https://api.github.com/repos/acme/widgets/pulls/9/comments" }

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

  def start_landing_workflow!(target)
    target.approve!(via: "operator")
    target.start_landing!
    target.save!
    workflow = WorkUnits::Launcher.instantiate(kind: "external_pr_merge", job: target)
    workflow.update_columns(state: "running", started_at: 1.minute.ago)
    workflow.work_unit.update_columns(state: "running")
    workflow
  end

  describe "close conditions" do
    it "closes the Job with external_pr_merged when the external PR is merged" do
      stub_external_pr(state: "closed", merged: true)
      expect { described_class.perform_now(job.id) }.to change { job.reload.state }.to("closed")
      expect(job.closure_reason).to eq("external_pr_merged")
    end

    it "stores merge_commit_sha as landed_sha when the external PR is merged" do
      stub_external_pr(state: "closed", merged: true, merge_commit_sha: "deadbeef1234")
      described_class.perform_now(job.id)
      expect(job.reload.landed_sha).to eq("deadbeef1234")
    end

    it "leaves landed_sha nil when merge_commit_sha is absent" do
      stub_external_pr(state: "closed", merged: true)
      described_class.perform_now(job.id)
      expect(job.reload.landed_sha).to be_nil
    end

    it "does not set landed_sha when the PR is only closed (not merged)" do
      stub_external_pr(state: "closed", merged: false)
      described_class.perform_now(job.id)
      expect(job.reload.landed_sha).to be_nil
    end

    it "closes the Job with external_pr_closed when the external PR is closed without merging" do
      stub_external_pr(state: "closed", merged: false)
      described_class.perform_now(job.id)
      expect(job.reload.closure_reason).to eq("external_pr_closed")
    end

    it "leaves the Job open when the external PR is still open" do
      stub_external_pr(state: "open", merged: false)
      expect { described_class.perform_now(job.id) }.not_to change { job.reload.state }
    end
  end

  describe "guards" do
    it "no-ops when the Job is already closed" do
      job.close_with_reason!("preempted")
      described_class.perform_now(job.id)
      # No GitHub call should be made
      expect(WebMock).not_to have_requested(:get, external_pr_url)
    end

    it "no-ops when the Job has no external_pr_number" do
      job.update!(external_pr_number: nil)
      described_class.perform_now(job.id)
      expect(WebMock).not_to have_requested(:get, external_pr_url)
    end

    it "no-ops when the Job also has a Syrus pr_number (handled by PollPullRequestJob)" do
      job.update!(pr_number: 7)
      described_class.perform_now(job.id)
      expect(WebMock).not_to have_requested(:get, external_pr_url)
    end

    it "no-ops for an archived repository" do
      repository.update!(archived_at: Time.current)
      described_class.perform_now(job.id)
      expect(WebMock).not_to have_requested(:get, external_pr_url)
    end
  end

  describe "external_pr kind Jobs" do
    let(:external_pr_job) do
      Job.create!(
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 9,
        state: "implemented"
      )
    end

    it "closes the external_pr Job with external_pr_merged when the PR is merged" do
      stub_external_pr(state: "closed", merged: true)
      expect { described_class.perform_now(external_pr_job.id) }
        .to change { external_pr_job.reload.state }.to("closed")
      expect(external_pr_job.closure_reason).to eq("external_pr_merged")
    end

    it "closes the external_pr Job with external_pr_closed when the PR closes without merging" do
      stub_external_pr(state: "closed", merged: false)
      described_class.perform_now(external_pr_job.id)
      expect(external_pr_job.reload.closure_reason).to eq("external_pr_closed")
    end

    it "leaves the external_pr Job open when the PR is still open" do
      stub_external_pr(state: "open", merged: false)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/9/reviews")
        .with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: "[]"
        )
      stub_issue_comments([])
      stub_review_comments([])
      expect { described_class.perform_now(external_pr_job.id) }
        .not_to change { external_pr_job.reload.state }
    end

    it "polls even when pr_number is also set on an external_pr kind Job" do
      external_pr_job.update_columns(pr_number: 55)
      stub_external_pr(state: "closed", merged: true)
      expect { described_class.perform_now(external_pr_job.id) }
        .to change { external_pr_job.reload.state }.to("closed")
    end
  end

  describe "review reactions for external_pr Jobs" do
    let(:external_pr_job) do
      Job.create!(
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 9,
        state: "implemented"
      )
    end

    let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/9/reviews" }

    def stub_reviews(reviews = [])
      stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: reviews.to_json
      )
    end

    before do
      stub_issue_comments([])
      stub_review_comments([])
    end

    it "flips an implemented external_pr Job to approved on an APPROVED review" do
      stub_external_pr(state: "open", merged: false)
      stub_reviews([
        { id: 1, state: "APPROVED", submitted_at: Time.current.iso8601,
          html_url: "https://github.com/acme/widgets/pull/9#pullrequestreview-1", user: { login: "reviewer" } }
      ])

      expect { described_class.perform_now(external_pr_job.id) }
        .to change { external_pr_job.reload.state }.from("implemented").to("approved")

      external_pr_job.reload
      expect(external_pr_job.approved_via).to eq("github_review")
      expect(external_pr_job.approval_evidence).to eq(
        "github_review_url" => "https://github.com/acme/widgets/pull/9#pullrequestreview-1"
      )
    end

    it "sets needs_attention_reason on a CHANGES_REQUESTED review" do
      stub_external_pr(state: "open", merged: false)
      stub_reviews([
        { id: 1, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
          html_url: nil, user: { login: "reviewer" } }
      ])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
    end

    it "clears needs_attention_reason once CHANGES_REQUESTED is resolved by APPROVED" do
      external_pr_job.update!(needs_attention: true, needs_attention_reason: "upstream_pr_changes_requested")
      stub_external_pr(state: "open", merged: false)
      stub_reviews([
        { id: 1, state: "APPROVED", submitted_at: Time.current.iso8601,
          html_url: "https://github.com/acme/widgets/pull/9#pullrequestreview-1", user: { login: "reviewer" } }
      ])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to be_nil
    end

    it "clears stale Syrus grader REQUEST_CHANGES reviews once current head checks pass" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      external_pr_job.update!(
        state: "approved",
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        pr_checks_sha: "abc123",
        pr_checks_state: "passing"
      )
      stub_external_pr(state: "open", merged: false, head_sha: "abc123")
      stub_reviews([
        { id: 11, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
          body: "Syrus ran the repository graders against this pull request and found failures:\n\n- rspec",
          html_url: nil, user: { login: "syrus-local[bot]", type: "Bot" } }
      ])
      stub_request(:put, "#{reviews_url}/11/dismissals").to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: 11, state: "DISMISSED" }.to_json
      )

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to be_nil
      expect(WebMock).to have_requested(:put, "#{reviews_url}/11/dismissals")
    end

    it "clears stale Syrus grader REQUEST_CHANGES reviews posted through the job user's PAT" do
      user.update!(github_handle: "syrus-operator")
      external_pr_job.update!(
        state: "approved",
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        pr_checks_sha: "abc123",
        pr_checks_state: "passing"
      )
      stub_external_pr(state: "open", merged: false, head_sha: "abc123")
      stub_reviews([
        { id: 16, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
          body: "Syrus ran the repository graders against this pull request and found failures:\n\n- rspec",
          html_url: nil, user: { login: "syrus-operator", type: "User" } }
      ])
      stub_request(:put, "#{reviews_url}/16/dismissals").to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: 16, state: "DISMISSED" }.to_json
      )

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to be_nil
      expect(WebMock).to have_requested(:put, "#{reviews_url}/16/dismissals")
    end

    it "keeps human REQUEST_CHANGES reviews blocked even when current head checks pass" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      external_pr_job.update!(
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        pr_checks_sha: "abc123",
        pr_checks_state: "passing"
      )
      stub_external_pr(state: "open", merged: false, head_sha: "abc123")
      stub_reviews([
        { id: 12, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
          body: "Please address this before merge.",
          html_url: nil, user: { login: "reviewer", type: "User" } }
      ])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
      expect(WebMock).not_to have_requested(:put, "#{reviews_url}/12/dismissals")
    end

    it "keeps copied Syrus grader text from another human reviewer blocked" do
      user.update!(github_handle: "syrus-operator")
      external_pr_job.update!(
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        pr_checks_sha: "abc123",
        pr_checks_state: "passing"
      )
      stub_external_pr(state: "open", merged: false, head_sha: "abc123")
      stub_reviews([
        { id: 17, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
          body: "Syrus ran the repository graders against this pull request and found failures:\n\n- rspec",
          html_url: nil, user: { login: "reviewer", type: "User" } }
      ])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
      expect(WebMock).not_to have_requested(:put, "#{reviews_url}/17/dismissals")
    end

    it "keeps stale Syrus REQUEST_CHANGES reviews blocked when current head checks are not passing" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      %w[pending failing].each_with_index do |state, index|
        external_pr_job.update!(
          needs_attention: true,
          needs_attention_reason: "upstream_pr_changes_requested",
          pr_checks_sha: "abc123",
          pr_checks_state: state
        )
        stub_external_pr(state: "open", merged: false, head_sha: "abc123")
        review_id = 13 + index
        stub_reviews([
          { id: review_id, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
            body: "Syrus ran the repository graders against this pull request and found failures:\n\n- rspec",
            html_url: nil, user: { login: "syrus-local[bot]", type: "Bot" } }
        ])

        described_class.perform_now(external_pr_job.id)

        expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
        expect(WebMock).not_to have_requested(:put, "#{reviews_url}/#{review_id}/dismissals")
      end
    end

    it "keeps stale Syrus REQUEST_CHANGES reviews blocked when cached passing checks are for an old head" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      external_pr_job.update!(
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        pr_checks_sha: "old123",
        pr_checks_state: "passing"
      )
      stub_external_pr(state: "open", merged: false, head_sha: "new456")
      stub_reviews([
        { id: 15, state: "CHANGES_REQUESTED", submitted_at: Time.current.iso8601,
          body: "Syrus ran the repository graders against this pull request and found failures:\n\n- rspec",
          html_url: nil, user: { login: "syrus-local[bot]", type: "Bot" } }
      ])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
      expect(WebMock).not_to have_requested(:put, "#{reviews_url}/15/dismissals")
    end

    it "does not react to reviews when the PR is merged" do
      stub_external_pr(state: "closed", merged: true)

      described_class.perform_now(external_pr_job.id)

      expect(WebMock).not_to have_requested(:get, reviews_url)
    end

    it "does not react to reviews when the PR is closed without merging" do
      stub_external_pr(state: "closed", merged: false)

      described_class.perform_now(external_pr_job.id)

      expect(WebMock).not_to have_requested(:get, reviews_url)
    end

    it "does not react to reviews for non-external_pr Jobs polled via the preempted-issue path" do
      stub_external_pr(state: "open", merged: false)

      described_class.perform_now(job.id)

      expect(WebMock).not_to have_requested(:get, "https://api.github.com/repos/acme/widgets/pulls/9/reviews")
    end

    it "does not ingest comments for non-external_pr Jobs polled via the preempted-issue path" do
      stub_external_pr(state: "open", merged: false)

      described_class.perform_now(job.id)

      expect(WebMock).not_to have_requested(:get, issue_comments_url)
      expect(WebMock).not_to have_requested(:get, review_comments_url)
    end

    it "suppresses transient GitHub failures while reading external PR reviews" do
      stub_external_pr(state: "open", merged: false)
      stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
        status: 500, headers: { "Content-Type" => "application/json" }, body: "{}"
      )

      expect(Rails.logger).to receive(:warn).with(/PollExternalPrJob.*transient GitHub polling failure/)

      expect { described_class.perform_now(external_pr_job.id) }.not_to raise_error
      expect(WebMock).not_to have_requested(:get, issue_comments_url)
      expect(WebMock).not_to have_requested(:get, review_comments_url)
    end
  end

  describe "comment ingestion for external_pr Jobs" do
    let(:external_pr_job) do
      Job.create!(
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 9,
        state: "implemented"
      )
    end

    let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/9/reviews" }

    def stub_reviews(reviews = [])
      stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: reviews.to_json
      )
    end

    before do
      stub_external_pr(state: "open", merged: false)
      stub_reviews([])
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
    end

    it "ingests issue and review comments with correct pr_type, attribution, and actionable classification" do
      user.update!(github_handle: "owner-handle")
      stub_issue_comments([
        { id: 1, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([
        { id: 2, body: "This line looks wrong", path: "lib/greet.rb", line: 3,
          user: { login: "rando" }, created_at: 30.minutes.ago.iso8601 }
      ])

      expect { described_class.perform_now(external_pr_job.id) }
        .to change { PrReviewComment.count }.by(2)

      issue_record = PrReviewComment.find_by(comment_kind: "issue")
      expect(issue_record.pr_type).to eq("external")
      expect(issue_record.attributed_to).to eq("job_owner")
      expect(issue_record.actionable).to be true

      review_record = PrReviewComment.find_by(comment_kind: "review")
      expect(review_record.pr_type).to eq("external")
      expect(review_record.attributed_to).to eq("external")
    end

    it "excludes Syrus's own bot comments via reject_syrus_bot_comments" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      stub_issue_comments([
        { id: 1, body: "## Grader failures\n\nsomething broke",
          user: { login: "syrus-local[bot]", type: "Bot" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      expect { described_class.perform_now(external_pr_job.id) }
        .not_to change { PrReviewComment.count }
    end

    it "does not duplicate rows on re-polling (github_comment_id uniqueness)" do
      stub_issue_comments([
        { id: 1, body: "Please fix", user: { login: "rando" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(external_pr_job.id)
      expect(PrReviewComment.count).to eq(1)

      # Force a re-fetch of the same already-seen comment by resetting the
      # watermark — PrCommentIngester's github_comment_id uniqueness lookup
      # is what prevents the duplicate here, not the watermark.
      external_pr_job.update!(last_seen_comment_at: nil)
      described_class.perform_now(external_pr_job.id)
      expect(PrReviewComment.count).to eq(1)
    end

    it "advances last_seen_comment_at to the newest ingested comment" do
      t1 = 1.hour.ago
      stub_issue_comments([
        { id: 1, body: "Please fix", user: { login: "rando" }, created_at: t1.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.last_seen_comment_at).to be_within(1.second).of(t1)
    end

    it "does not reprocess recorded comments within the watermark overlap" do
      t1 = 1.hour.ago
      external_pr_job.update!(last_seen_comment_at: t1)
      PrReviewComment.create!(
        job: external_pr_job,
        pr_type: "external",
        comment_kind: "issue",
        github_comment_id: 1
      )
      stub_issue_comments([
        { id: 1, body: "Old comment", user: { login: "rando" }, created_at: (t1 - 1.minute).iso8601 }
      ])
      stub_review_comments([])

      expect { described_class.perform_now(external_pr_job.id) }
        .not_to change { PrReviewComment.count }
    end
  end

  describe "fork PR feedback waiting state" do
    let(:external_pr_job) do
      Job.create!(
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 9,
        external_pr_fork: true,
        state: "implemented"
      )
    end

    let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/9/reviews" }

    def stub_reviews(reviews = [])
      stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: reviews.to_json
      )
    end

    before do
      stub_external_pr(state: "open", merged: false)
      stub_reviews([])
    end

    it "sets needs_attention_reason to upstream_pr_changes_requested on an actionable job-owner comment" do
      user.update!(github_handle: "owner-handle")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
    end

    it "does not set needs_attention for a non-actionable comment" do
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: false, reason: "just praise", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "nice work", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention?).to be false
    end

    it "sends a notification but does not set needs_attention for an actionable external-attributed comment under the default confirm policy" do
      repository.update!(feedback_policy: "confirm")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "Please add a test for this", user: { login: "stranger" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      expect { described_class.perform_now(external_pr_job.id) }
        .to change { user.notifications.where(kind: "external_pr_feedback").count }.by(1)

      expect(external_pr_job.reload.needs_attention?).to be false
      expect(user.notifications.where(kind: "external_pr_feedback").last.body).to include("stranger")
    end

    it "does not treat an external-attributed comment as qualifying when feedback_policy is auto" do
      repository.update!(feedback_policy: "auto")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "Please add a test for this", user: { login: "stranger" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      expect { described_class.perform_now(external_pr_job.id) }
        .to change { user.notifications.where(kind: "external_pr_feedback").count }.by(1)

      expect(external_pr_job.reload.needs_attention?).to be false
    end

    it "unapproves an already-approved fork Job when qualifying feedback arrives" do
      user.update!(github_handle: "owner-handle")
      external_pr_job.approve!(via: "operator")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      expect(external_pr_job.approved?).to be true

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.state).to eq("implemented")
    end

    it "preempts an active landing workflow when qualifying fork feedback arrives" do
      user.update!(github_handle: "owner-handle")
      landing = start_landing_workflow!(external_pr_job)
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "Please fix this before landing",
          user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload).to be_implemented
      expect(external_pr_job.approved_at).to be_nil
      expect(landing.reload).to be_cancelled
    end

    it "does not set needs_attention for a same-repo (non-fork) external PR Job on qualifying feedback (it dispatches a fix-and-push workflow instead)" do
      external_pr_job.update!(external_pr_fork: false)
      user.update!(github_handle: "owner-handle")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention?).to be false
    end
  end

  describe "same-repo PR feedback fix-and-push" do
    let(:external_pr_job) do
      Job.create!(
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 9,
        external_pr_fork: false,
        branch_name: "dependabot/bundler/rack-3.1.1",
        state: "implemented"
      )
    end

    let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/9/reviews" }

    def stub_reviews(reviews = [])
      stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: reviews.to_json
      )
    end

    before do
      stub_external_pr(state: "open", merged: false)
      stub_reviews([])
      user.update!(github_handle: "owner-handle")
    end

    def stub_actionable_owner_comment(body: "Please fix the typo")
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      stub_issue_comments([
        { id: 1, body: body, user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      stub_review_comments([])
    end

    it "dispatches a Workflows::ExternalPrFeedback workflow for an actionable job-owner comment" do
      stub_actionable_owner_comment

      expect { described_class.perform_now(external_pr_job.id) }
        .to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      workflow = external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").last
      expect(workflow.work_unit).to have_attributes(kind: "external_pr_feedback")
      expect(workflow.artifact("pr_comments")).not_to be_empty
    end

    it "unapproves an already-approved same-repo Job when qualifying feedback arrives" do
      external_pr_job.approve!(via: "operator")
      stub_actionable_owner_comment

      expect(external_pr_job.approved?).to be true

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.approved?).to be false
    end

    it "preempts landing and instantiates same-repo feedback while holding the Job transaction" do
      landing = start_landing_workflow!(external_pr_job)
      stub_actionable_owner_comment(body: "Fix this before landing")
      allow(WorkUnits::Launcher).to receive(:instantiate).and_wrap_original do |method, **args|
        if args[:kind] == "external_pr_feedback"
          expect(ActiveRecord::Base.connection.transaction_open?).to be(true)
          expect(args.fetch(:job).reload).to be_implemented
        end
        method.call(**args)
      end

      expect {
        described_class.perform_now(external_pr_job.id)
      }.to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      expect(external_pr_job.reload).to be_implemented
      expect(external_pr_job.approved_at).to be_nil
      expect(landing.reload).to be_cancelled
    end

    it "retains accepted feedback behind unrelated active work" do
      active_workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: external_pr_job)
      external_pr_job.approve!(via: "operator")
      stub_actionable_owner_comment(body: "Fix this after the visual review")

      expect {
        described_class.perform_now(external_pr_job.id)
      }.to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      feedback = external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").last
      expect(external_pr_job.reload).to be_implemented
      expect(external_pr_job.approved_at).to be_nil
      expect(external_pr_job.last_seen_comment_at).to be_present
      expect(feedback.work_unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::ActiveWorkLock::REASON
      )
      expect(active_workflow.work_unit.reload).to be_active
    end

    it "does not set needs_attention_reason (unlike the fork waiting-state path)" do
      stub_actionable_owner_comment

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.reload.needs_attention?).to be false
    end

    it "the dispatched workflow pushes successfully to a non-syrus/-prefixed branch name" do
      stub_actionable_owner_comment

      described_class.perform_now(external_pr_job.id)

      workflow = external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").last
      push_step = workflow.steps.find_by(kind: "push")
      expect(push_step).not_to be_nil
      expect(workflow.job.branch_name).to eq("dependabot/bundler/rack-3.1.1")
    end

    it "does not dispatch a duplicate workflow while a feedback workflow is already active" do
      stub_actionable_owner_comment
      described_class.perform_now(external_pr_job.id)
      expect(external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count).to eq(1)

      stub_issue_comments([
        { id: 1, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 },
        { id: 2, body: "Also fix this", user: { login: "owner-handle" }, created_at: 30.minutes.ago.iso8601 }
      ])

      expect { described_class.perform_now(external_pr_job.id) }
        .not_to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }
    end

    it "dispatches feedback received while the previous feedback workflow was active on the next poll" do
      first_created_at = 1.hour.ago
      second_created_at = 30.minutes.ago
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      first = { id: 1, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: first_created_at.iso8601 }
      second = { id: 2, body: "Also fix this", user: { login: "owner-handle" }, created_at: second_created_at.iso8601 }
      stub_issue_comments([ first ])
      stub_review_comments([])
      described_class.perform_now(external_pr_job.id)

      stub_issue_comments([ first, second ])
      expect {
        described_class.perform_now(external_pr_job.id)
      }.not_to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }
      expect(external_pr_job.reload.last_seen_comment_at).to be_within(1.second).of(first_created_at)
      expect(PrReviewComment.find_by!(github_comment_id: 2).handling_workflow_id).to be_nil

      external_pr_job.workflows.update_all(state: "succeeded")
      WorkUnits::TerminalWorkflowSync.for_job(external_pr_job)

      expect {
        described_class.perform_now(external_pr_job.id)
      }.to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      expect(PrReviewComment.find_by!(github_comment_id: 2).handling_workflow_id).to be_present
      expect(external_pr_job.reload.last_seen_comment_at).to be_within(1.second).of(second_created_at)
    end

    it "conforms to the model when later polls interleave after active-workflow intake", :ci_only do
      watermark = 2.hours.ago
      comment_created_at = 1.hour.ago
      external_pr_job.update!(last_seen_comment_at: watermark)
      active = WorkUnits::Launcher.instantiate(kind: "external_pr_feedback", job: external_pr_job)
      comment = Sawyer::Resource.new(
        Sawyer::Agent.new("https://api.github.com"),
        id: 91,
        body: "Fix the feedback that arrived during the earlier pass",
        user: { login: "owner-handle" },
        created_at: comment_created_at
      )
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )

      intake = described_class.new
      intake.instance_variable_set(:@job, external_pr_job.reload)
      intake.instance_variable_set(:@slug, repository.slug)
      intake.instance_variable_set(
        :@client,
        instance_double(GithubClient, pr_issue_comments: [ comment ], pr_review_comments: [])
      )
      intake.send(:ingest_pr_comments)

      pending = PrReviewComment.find_by!(job: external_pr_job, github_comment_id: comment.id)
      expect(pending.handling_workflow_id).to be_nil
      expect(external_pr_job.reload.last_seen_comment_at).to be_within(1.second).of(watermark)

      active.update_columns(state: "succeeded")
      WorkUnits::TerminalWorkflowSync.for_job(external_pr_job)

      dispatch = lambda do |barrier|
        poller = described_class.new
        poller.instance_variable_set(:@job, Job.find(external_pr_job.id))
        local_record = PrReviewComment.find(pending.id)
        barrier.wait(:observed_unowned_external_comment)
        poller.send(:dispatch_fix_and_push!, [ local_record ], [ comment ])
      end

      run_concurrent_writers([ dispatch, dispatch ], barrier_timeout: 2) do
        pending.reload
        feedback_workflows = external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").order(:id)
        expect(feedback_workflows.count).to eq(2)
        expect(pending.handling_workflow).to eq(feedback_workflows.last)
        expect(feedback_workflows.last.artifact("pr_review_comment_ids")).to eq([ pending.id ])
      end
    end

    it "dispatches newly reported feedback with the same timestamp as the watermark" do
      created_at = 1.hour.ago
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      first = { id: 1, body: "Fix the first edge case", user: { login: "owner-handle" }, created_at: created_at.iso8601 }
      second = { id: 2, body: "Fix the second edge case", user: { login: "owner-handle" }, created_at: created_at.iso8601 }
      stub_issue_comments([ first ])
      stub_review_comments([])
      described_class.perform_now(external_pr_job.id)

      external_pr_job.workflows.update_all(state: "succeeded")
      WorkUnits::TerminalWorkflowSync.for_job(external_pr_job)
      stub_issue_comments([ first, second ])

      expect {
        described_class.perform_now(external_pr_job.id)
      }.to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      expect(PrReviewComment.find_by!(github_comment_id: 2).handling_workflow_id).to be_present
    end

    it "dispatches newly reported feedback older than the watermark" do
      newer_created_at = 30.minutes.ago
      older_created_at = 1.hour.ago
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )
      newer = { id: 1, body: "Fix the visible edge case", user: { login: "owner-handle" }, created_at: newer_created_at.iso8601 }
      older = { id: 2, body: "Fix the delayed edge case", user: { login: "owner-handle" }, created_at: older_created_at.iso8601 }
      stub_issue_comments([ newer ])
      stub_review_comments([])
      described_class.perform_now(external_pr_job.id)

      external_pr_job.workflows.update_all(state: "succeeded")
      WorkUnits::TerminalWorkflowSync.for_job(external_pr_job)
      stub_issue_comments([ older, newer ])

      expect {
        described_class.perform_now(external_pr_job.id)
      }.to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      expect(PrReviewComment.find_by!(github_comment_id: 2).handling_workflow_id).to be_present
      expect(external_pr_job.reload.last_seen_comment_at).to be_within(1.second).of(newer_created_at)
    end

    it "does not dispatch a duplicate workflow when a conflicting WorkUnit slips past the active-unit precheck" do
      # `pending_external_pr_feedback?`'s active-feedback check is a
      # plain unlocked SELECT with a TOCTOU gap. Simulate it losing the
      # race and confirm WorkUnits::Launcher itself still refuses to
      # materialize a second Workflow.
      stub_actionable_owner_comment
      existing = WorkUnits::Launcher.instantiate(kind: "external_pr_feedback", job: external_pr_job)
      allow(WorkUnits::Ownership).to receive(:active_for_job_kind?).and_return(false)

      expect {
        described_class.perform_now(external_pr_job.id)
      }.not_to change { Workflow.count }

      expect(external_pr_job.workflows.where(trigger_kind: "external_pr_feedback")).to contain_exactly(existing)
      expect(existing.work_unit.reload).to be_active
    end

    it "does not react to needs_attention_reason=upstream_pr_changes_requested for fork Jobs (fork path unaffected)" do
      fork_job = Job.create!(
        user: user, repository: repository, kind: "external_pr",
        external_pr_number: 10, external_pr_fork: true, state: "implemented"
      )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/10")
        .with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: { number: 10, state: "open", merged: false }.to_json
        )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/10/reviews")
        .with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/10/comments")
        .with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: [ { id: 5, body: "Please fix the typo", user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 } ].to_json
        )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/10/comments")
        .with(query: hash_including({})).to_return(
          status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json
        )
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )

      described_class.perform_now(fork_job.id)

      expect(fork_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
      expect(fork_job.workflows.where(trigger_kind: "external_pr_feedback")).to be_empty
    end
  end

  describe "bot-authored same-repository PRs" do
    let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/9/reviews" }
    let(:external_pr_job) do
      Job.create!(
        user: user, repository: repository, kind: "external_pr", external_pr_number: 9,
        external_pr_fork: false, external_pr_author: "dependabot[bot]",
        branch_name: "dependabot/github_actions/actions/deploy-pages-5", state: "implemented"
      )
    end
    let(:landing_review_body) do
      "Syrus ran required checks on this pull request before landing and the following failed:\n\n- **rspec**"
    end

    def stub_bot_pr(created_at: 2.days.ago, head_sha: "abc123")
      stub_request(:get, external_pr_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: {
          number: 9, state: "open", merged: false, created_at: created_at.iso8601,
          user: { login: "dependabot[bot]", type: "Bot" },
          head: { sha: head_sha, ref: external_pr_job.branch_name, repo: { full_name: "acme/widgets" } }
        }.to_json
      )
    end

    def stub_reviews(reviews)
      stub_request(:get, reviews_url).with(query: hash_including({})).to_return(
        status: 200, headers: { "Content-Type" => "application/json" }, body: reviews.to_json
      )
    end

    before do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      stub_issue_comments([])
      stub_review_comments([])
      external_pr_job.approve!(via: "operator")
      external_pr_job.update!(needs_attention: true, needs_attention_reason: "upstream_pr_changes_requested")
    end

    # Regression: an approved Dependabot PR sat for months behind Syrus's own
    # landing grader review. The review's wording was not recognised as
    # Syrus's, so it was never dismissed even after the head went green.
    it "dismisses Syrus's own landing grader review once the current head passes" do
      external_pr_job.update!(pr_checks_sha: "abc123", pr_checks_state: "passing")
      stub_bot_pr
      stub_reviews([
        { id: 21, state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, body: landing_review_body,
          user: { login: "syrus-local[bot]", type: "Bot" } }
      ])
      stub_request(:put, "#{reviews_url}/21/dismissals").to_return(
        status: 200, headers: { "Content-Type" => "application/json" }, body: { id: 21, state: "DISMISSED" }.to_json
      )

      described_class.perform_now(external_pr_job.id)

      expect(WebMock).to have_requested(:put, "#{reviews_url}/21/dismissals")
      expect(external_pr_job.reload.needs_attention_reason).to be_nil
      expect(external_pr_job).to be_approved
    end

    it "routes requested changes to Syrus's repair instead of waiting for the bot" do
      stub_bot_pr
      stub_reviews([
        { id: 22, state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, body: "Pin the action to a SHA.",
          user: { login: "maintainer", type: "User" } }
      ])

      expect { described_class.perform_now(external_pr_job.id) }
        .to change { external_pr_job.workflows.where(trigger_kind: "external_pr_feedback").count }.by(1)

      workflow = external_pr_job.workflows.find_by!(trigger_kind: "external_pr_feedback")
      expect(workflow.artifact("pr_comments").map { |comment| comment["body"] }).to eq([ "Pin the action to a SHA." ])
      expect(external_pr_job.reload).not_to be_approved
    end

    it "asks Dependabot to recreate a stale PR instead of repairing it" do
      stub_bot_pr(created_at: 90.days.ago)
      stub_reviews([
        { id: 23, state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, body: landing_review_body,
          user: { login: "syrus-local[bot]", type: "Bot" } }
      ])
      comment = stub_request(:post, issue_comments_url)
        .with(body: hash_including(body: ExternalPrBotPolicy::RECREATE_COMMENT))
        .to_return(status: 201, headers: { "Content-Type" => "application/json" }, body: { id: 99 }.to_json)

      described_class.perform_now(external_pr_job.id)

      expect(comment).to have_been_requested.once
      expect(external_pr_job.workflows.where(trigger_kind: "external_pr_feedback")).to be_empty
      expect(external_pr_job.reload.external_pr_bot_recovery).to include("refresh_count" => 1)
    end

    it "keeps a human-authored same-repository PR waiting for its author" do
      stub_external_pr(state: "open", merged: false)
      stub_reviews([
        { id: 24, state: "CHANGES_REQUESTED", submitted_at: 1.hour.ago.iso8601, body: "Please rename this.",
          user: { login: "maintainer", type: "User" } }
      ])

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.workflows.where(trigger_kind: "external_pr_feedback")).to be_empty
      expect(external_pr_job.reload.needs_attention_reason).to eq("upstream_pr_changes_requested")
    end

    it "does not treat a dependency-bot command comment as agent feedback" do
      user.update!(github_handle: "owner-handle")
      external_pr_job.update!(needs_attention: false, needs_attention_reason: nil)
      stub_bot_pr
      stub_reviews([])
      stub_issue_comments([
        { id: 31, body: ExternalPrBotPolicy::RECREATE_COMMENT, user: { login: "owner-handle" }, created_at: 1.hour.ago.iso8601 }
      ])
      allow(PrCommentClassifier).to receive(:call).and_return(
        PrCommentClassifier::Result.new(actionable: true, reason: "requests a change", error: nil)
      )

      described_class.perform_now(external_pr_job.id)

      expect(external_pr_job.workflows.where(trigger_kind: "external_pr_feedback")).to be_empty
    end
  end
end
