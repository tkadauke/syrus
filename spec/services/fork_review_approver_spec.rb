require "rails_helper"

RSpec.describe ForkReviewApprover do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:upstream) { Factories.repository(user: user, owner: "upstream-org", name: "widgets") }
  let_it_be(:fork_repo) { Factories.repository(user: user, owner: "acme", name: "widgets-fork") }
  let_it_be(:job) do
    j = Factories.job(repository: fork_repo, issue_number: 42, target_repository: upstream)
    j.update!(branch_name: "syrus/issue-42-#{j.id}", fork_review_pr_number: 7, state: "implemented")
    j
  end

  let(:fork_client) { GithubClient.for_user(user) }
  let(:fork_pr_url) { "https://api.github.com/repos/#{fork_repo.slug}/pulls/7" }
  let(:upstream_pr_url) { "https://api.github.com/repos/#{upstream.slug}/pulls" }

  def stub_close_fork_pr(status: 200)
    stub_request(:patch, fork_pr_url).with(body: hash_including(state: "closed")).to_return(status: status)
  end

  def stub_open_upstream_pr(pr_number:)
    headers = { "Content-Type" => "application/json" }
    stub_request(:get, upstream_pr_url).with(query: hash_including(state: "open")).to_return(headers: headers, body: "[]")
    stub_request(:post, upstream_pr_url)
      .with(body: hash_including(base: upstream.default_branch, head: "#{fork_repo.owner}:#{job.branch_name}"))
      .to_return(headers: headers, body: { number: pr_number }.to_json)
  end

  describe "#call" do
    it "closes the fork review PR, opens the upstream PR, and saves pr_number" do
      stub_close_fork_pr
      stub_open_upstream_pr(pr_number: 99)

      described_class.new(job, fork_client: fork_client).call(
        review_url: "https://github.com/acme/widgets-fork/pull/7#review-1",
        fork_pr_merged: false
      )

      job.reload
      expect(job.pr_number).to eq(99)
      expect(job.pr_repository_id).to eq(upstream.id)
      expect(WebMock).to have_requested(:patch, fork_pr_url)
    end

    it "skips closing the fork PR when fork_pr_merged: true (accidental merge)" do
      stub_open_upstream_pr(pr_number: 100)

      described_class.new(job, fork_client: fork_client).call(
        review_url: "https://github.com/acme/widgets-fork/pull/7",
        fork_pr_merged: true
      )

      expect(job.reload.pr_number).to eq(100)
      expect(WebMock).not_to have_requested(:patch, fork_pr_url)
    end

    it "is idempotent when pr_number is already set" do
      job.update!(pr_number: 77)

      described_class.new(job, fork_client: fork_client).call(
        review_url: "https://github.com/acme/widgets-fork/pull/7#review-1",
        fork_pr_merged: false
      )

      expect(job.reload.pr_number).to eq(77)
      expect(WebMock).not_to have_requested(:post, upstream_pr_url)
      expect(WebMock).not_to have_requested(:patch, fork_pr_url)
    end

    it "uses the latest succeeded workflow's pr_title artifact for the upstream PR" do
      workflow = job.workflows.last
      workflow.set_artifact!("pr_title", "Add greeting helper")
      workflow.set_artifact!("pr_body", "This adds a greeting.")
      workflow.update!(state: "succeeded")

      stub_close_fork_pr
      stub_open_upstream_pr(pr_number: 101)

      described_class.new(job, fork_client: fork_client).call(
        review_url: "review-url",
        fork_pr_merged: false
      )

      expect(WebMock).to have_requested(:post, upstream_pr_url).with { |request|
        payload = JSON.parse(request.body)
        expect(payload.fetch("title")).to eq("Add greeting helper")
        expect(payload.fetch("body")).to include("This adds a greeting.", "fork staging PR")
      }
    end

    context "with self review policy" do
      before do
        fork_repo.update!(review_policy: "self")
        stub_close_fork_pr
        stub_open_upstream_pr(pr_number: 102)
        # Keep this fixture terminal so the example isolates fork-review
        # propagation rather than concurrent workflow bookkeeping.
        job.runs.update_all(state: "succeeded")
        job.workflows.each do |workflow|
          workflow.update!(state: "succeeded")
          workflow.work_unit&.update!(state: "succeeded")
        end
      end

      it "auto-approves the job for landing" do
        expect {
          described_class.new(job, fork_client: fork_client).call(
            review_url: "review-url",
            fork_pr_merged: false
          )
        }.to change { job.reload.state }.from("implemented").to("approved")
      end
    end

    context "with two_person review policy" do
      before do
        fork_repo.update!(review_policy: "two_person")
        stub_close_fork_pr
        stub_open_upstream_pr(pr_number: 103)
      end

      it "does not auto-approve the job for landing" do
        described_class.new(job, fork_client: fork_client).call(
          review_url: "review-url",
          fork_pr_merged: false
        )

        expect(job.reload.state).to eq("implemented")
      end

      it "creates a JobApproval for the job owner when reviewer github_handle cannot be matched" do
        expect {
          described_class.new(job, fork_client: fork_client).call(
            review_url: "review-url",
            reviewer_github_handle: nil,
            fork_pr_merged: false
          )
        }.to change { job.job_approvals.count }.by(1)

        expect(job.job_approvals.last.user).to eq(job.owner_user)
      end

      it "creates a JobApproval for the matched Syrus user when reviewer github_handle is known" do
        reviewer = Factories.user(github_handle: "alice-dev")

        expect {
          described_class.new(job, fork_client: fork_client).call(
            review_url: "review-url",
            reviewer_github_handle: "alice-dev",
            fork_pr_merged: false
          )
        }.to change { job.job_approvals.count }.by(1)

        expect(job.job_approvals.last.user).to eq(reviewer)
      end

      it "falls back to job owner when reviewer github_handle doesn't match any Syrus user" do
        expect {
          described_class.new(job, fork_client: fork_client).call(
            review_url: "review-url",
            reviewer_github_handle: "unknown-person",
            fork_pr_merged: false
          )
        }.to change { job.job_approvals.count }.by(1)

        expect(job.job_approvals.last.user).to eq(job.owner_user)
      end

      it "is idempotent on repeated calls (does not duplicate JobApproval)" do
        described_class.new(job, fork_client: fork_client).call(
          review_url: "review-url",
          reviewer_github_handle: nil,
          fork_pr_merged: false
        )

        expect {
          described_class.new(job, fork_client: fork_client).call(
            review_url: "review-url",
            reviewer_github_handle: nil,
            fork_pr_merged: false
          )
        }.not_to change { job.job_approvals.count }
      end
    end

    context "with final_say review policy" do
      before do
        fork_repo.update!(review_policy: "final_say")
        stub_close_fork_pr
        stub_open_upstream_pr(pr_number: 105)
      end

      it "creates a JobApproval for the fork PR approver (owner fallback)" do
        expect {
          described_class.new(job, fork_client: fork_client).call(
            review_url: "review-url",
            reviewer_github_handle: nil,
            fork_pr_merged: false
          )
        }.to change { job.job_approvals.count }.by(1)
      end

      it "does not auto-approve the job for landing" do
        described_class.new(job, fork_client: fork_client).call(
          review_url: "review-url",
          fork_pr_merged: false
        )

        expect(job.reload.state).to eq("implemented")
      end
    end

    it "continues opening the upstream PR even if closing the fork PR fails" do
      stub_close_fork_pr(status: 500)
      stub_open_upstream_pr(pr_number: 104)

      described_class.new(job, fork_client: fork_client).call(
        review_url: "review-url",
        fork_pr_merged: false
      )

      expect(job.reload.pr_number).to eq(104)
    end
  end
end
