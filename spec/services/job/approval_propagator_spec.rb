require "rails_helper"

RSpec.describe Job::ApprovalPropagator do
  let(:user) { Factories.user(email_address: "operator@example.com") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job_record(repository: repository, issue_number: 42) }
  let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/123/reviews" }
  let(:reviews) { %r{api[.]github[.]com/repos/acme/widgets/pulls/123/reviews(?:[?]|$)} }

  def stub_dismissal(id)
    stub_request(:put, "#{reviews_url}/#{id}/dismissals")
      .with(body: hash_including(message: "Dismissed via Syrus."))
      .to_return_json(body: { id:, state: "DISMISSED" })
  end

  def stub_author(login)
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/123")
      .to_return_json(body: { user: { login: } })
  end

  def stub_approval(token, id)
    stub_request(:post, reviews_url)
      .with(headers: { "Authorization" => "token #{token}" },
        body: hash_including(event: "APPROVE", body: a_string_including("operator@example.com")))
      .to_return_json(body: { id: })
  end

  describe ".approve" do
    before do
      allow_any_instance_of(Installation).to receive(:fresh_token).and_return("installation-token")
    end

    it "posts a review as the approving user's own PAT when their login differs from the PR author" do
      user.update!(github_token: "operator-pat")
      job.update!(pr_number: 123)
      stub_author("pr-author")
      stub_request(:get, "https://api.github.com/user").to_return_json(body: { login: "operator-login" })
      stub_approval("operator-pat", 987)

      result = described_class.approve(job, user: user)

      expect(result).to be_success
      expect(result.message).to eq("GitHub review left.")
      expect(job.reload.approval_evidence).to include("github_review_id" => 987)
    end

    it "posts as the App/bot when the approving user is the PR's literal author, crediting them in the body" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(user: user, account_login: "acme")
      repository.update!(installation: installation)
      user.update!(github_token: "operator-pat")
      job.update!(pr_number: 123)
      stub_author("operator-login")
      stub_request(:get, "https://api.github.com/user").to_return_json(body: { login: "operator-login" })
      stub_approval("installation-token", 555)

      result = described_class.approve(job, user: user)

      expect(result).to be_success
      expect(job.reload.approval_evidence).to include("github_review_id" => 555)
    end

    it "falls back to the App/bot when the approver has no connected PAT and isn't the PR author" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(user: user, account_login: "acme")
      repository.update!(installation: installation)
      job.update!(pr_number: 123)
      stub_author("someone-else")
      stub_approval("installation-token", 111)

      result = described_class.approve(job, user: user)

      expect(result).to be_success
      expect(job.reload.approval_evidence).to include("github_review_id" => 111)
    end

    it "skips gracefully when no usable credential exists at all" do
      job.update!(pr_number: 123)

      result = described_class.approve(job, user: user)

      expect(result).to be_skipped
      expect(a_request(:post, reviews_url)).not_to have_been_made
      expect(result.message).to be_nil
      expect(job.reload.approval_evidence).to eq({})
    end

    it "skips when the repository opts out" do
      github_api = stub_request(:any, %r{\Ahttps://api[.]github[.]com/}).to_return_json(body: {})
      user.update!(github_token: "operator-pat")
      repository.update!(approval_propagates_to_github: false)
      job.update!(pr_number: 123)

      result = described_class.approve(job, user: user)

      expect(result).to be_skipped
      expect(github_api).not_to have_been_requested
      expect(result.message).to be_nil
    end

    it "skips when the job has no PR" do
      github_api = stub_request(:any, %r{\Ahttps://api[.]github[.]com/}).to_return_json(body: {})
      user.update!(github_token: "operator-pat")
      result = described_class.approve(job, user: user)

      expect(result).to be_skipped
      expect(github_api).not_to have_been_requested
    end

    it "swallows Octokit errors and returns an operator-facing note" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(user: user, account_login: "acme")
      repository.update!(installation: installation)
      job.update!(pr_number: 123)
      stub_author("someone-else")
      stub_request(:post, reviews_url).to_return_json(status: 422, body: { message: "Review rejected" })

      result = described_class.approve(job, user: user)

      expect(result).to be_failure
      expect(result.message).to include("GitHub review failed")
      expect(job.reload.approval_evidence).to eq({})
    end

    it "keeps a posted review successful when landing locks the review-id bookkeeping write" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(user: user, account_login: "acme")
      repository.update!(installation: installation)
      job.update!(pr_number: 123)
      stub_author("someone-else")
      posted = stub_approval("installation-token", 111)
      allow(job).to receive(:save!).and_raise(ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded")

      allow(Rails.logger).to receive(:warn).and_call_original

      result = described_class.approve(job, user: user)

      expect(result).to be_success
      expect(posted).to have_been_requested
      expect(Rails.logger).to have_received(:warn).with(a_string_including("ActiveRecord::LockWaitTimeout"))
      expect(job.reload.approval_evidence).not_to have_key("github_review_id")
    end
  end

  describe ".dismiss" do
    before { user.update!(github_token: "operator-pat") }

    it "dismisses a recorded GitHub review" do
      job.update!(pr_number: 123)
      dismissal = stub_dismissal(555)

      result = described_class.dismiss(job, 555, user: user)
      expect(dismissal).to have_been_requested

      expect(result).to be_success
      expect(result.message).to eq("GitHub review dismissed.")
    end

    it "looks up the approved review and dismisses it when no review id was captured" do
      job.update!(pr_number: 123)
      stub_request(:get, reviews).to_return_json(body: [
        { id: 111, state: "COMMENTED" },
        { id: 222, state: "APPROVED" }
      ])
      dismissal = stub_dismissal(222)

      result = described_class.dismiss(job, nil, user: user)
      expect(dismissal).to have_been_requested

      expect(result).to be_success
      expect(result.message).to eq("GitHub review dismissed.")
    end

    it "skips when no review id was captured and no APPROVED review is found" do
      job.update!(pr_number: 123)
      stub_request(:get, reviews).to_return_json(body: [
        { id: 111, state: "COMMENTED" }
      ])
      no_dismissal = stub_request(:put, %r{/reviews/\d+/dismissals}).to_return(status: 200)

      result = described_class.dismiss(job, nil, user: user)
      expect(no_dismissal).not_to have_been_requested

      expect(result).to be_skipped
      expect(a_request(:post, reviews_url)).not_to have_been_made
    end

    it "skips the lookup entirely when a review id was already captured" do
      job.update!(pr_number: 123)
      no_lookup = stub_request(:get, reviews).to_return_json(body: [])
      dismissal = stub_dismissal(555)

      result = described_class.dismiss(job, 555, user: user)
      expect(no_lookup).not_to have_been_requested
      expect(dismissal).to have_been_requested

      expect(result).to be_success
    end
  end
end
