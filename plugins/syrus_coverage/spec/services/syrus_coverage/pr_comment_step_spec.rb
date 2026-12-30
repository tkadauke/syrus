require "rails_helper"

RSpec.describe SyrusCoverage::PrCommentStep do
  let(:job) { Factories.job_with_run(step_attrs: { kind: "coverage_pr_comment" }, run_attrs: { state: "running" }, credential_mode: "pat") }
  let(:workflow) { job.workflows.sole }
  let(:handler) { described_class.new(job.runs.sole) }
  let(:comments_url) { "https://api.github.com/repos/#{job.repository.slug}/issues/42/comments" }
  let(:update_url) { "https://api.github.com/repos/#{job.repository.slug}/issues/comments/777" }
  let(:headers) { { "Content-Type" => "application/json" } }
  let(:pr_comment_body) do
    "#{SyrusCoverage::PrCommentFormatter::MARKER}\n## Test Coverage Report\n\n| Metric | Value |"
  end

  before do
    job.user.update!(github_handle: "operator", github_token: "ghp_test")
  end

  def expect_no_comments
    handler.call
    expect(a_request(:any, %r{api.github.com/repos/.*/issues/.*comments})).not_to have_been_made
  end

  context "when coverage artifact has no pr_comment_body" do
    before { job.update!(pr_number: 42) }

    it "skips without calling the GitHub API" do
      SyrusCoverage::Artifact.write!(workflow, { "summary" => { "lines_pct" => 80 } })
      expect_no_comments
    end

    it "skips gracefully when coverage artifact is nil" do
      expect_no_comments
    end

    it "skips gracefully when coverage_unavailable is true" do
      SyrusCoverage::Artifact.write!(workflow, { "coverage_unavailable" => true })
      expect_no_comments
    end
  end

  context "when pr_comment_body is set but no PR exists" do
    it "skips when job has no pr_number" do
      SyrusCoverage::Artifact.write!(workflow, { "pr_comment_body" => pr_comment_body })
      expect_no_comments
    end
  end

  context "when pr_comment_body is set and PR exists" do
    let(:comments) { [] }
    let(:list_status) { 200 }
    let(:requests) { [] }

    before do
      job.update!(pr_number: 42)
      SyrusCoverage::Artifact.write!(workflow, { "pr_comment_body" => pr_comment_body })
      stub_request(:get, comments_url).with(query: hash_including({})).to_return do
        requests << :list
        { status: list_status, headers: headers, body: comments.to_json }
      end
      stub_request(:post, comments_url).with(body: hash_including("body" => pr_comment_body)).to_return do
        requests << :post
        { status: 201, headers: headers, body: { id: 99 }.to_json }
      end
      stub_request(:patch, update_url).with(body: hash_including("body" => pr_comment_body))
        .to_return(status: 200, headers: headers, body: { id: 777 }.to_json)
    end

    context "when no existing coverage comment is found" do
      it "creates a new comment" do
        handler.call
        expect(requests.count(:post)).to eq(1)
      end

      it "queries PR comments before posting" do
        handler.call
        expect(requests.index(:list)).to be < requests.index(:post)
      end

      it "uses the Job authorship credential when an App installation is active" do
        AppSetting.current.update!(github_app_id: 123, github_app_slug: "syrus-local")
        job.user.update!(github_token: "ghp_operator_token")
        installation = Factories.installation(
          user: job.user,
          cached_token: "installation-token",
          cached_token_expires_at: 1.hour.from_now
        )
        job.repository.update!(installation: installation)
        job.update!(credential_mode: "pat")
        list_request = stub_request(:get, comments_url)
          .with(query: hash_including({}), headers: { "Authorization" => "token ghp_operator_token" })
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
        post_request = stub_request(:post, comments_url)
          .with(headers: { "Authorization" => "token ghp_operator_token" })
          .to_return(status: 201, headers: { "Content-Type" => "application/json" }, body: { id: 99 }.to_json)

        handler.call

        expect(list_request).to have_been_requested
        expect(post_request).to have_been_requested
      end
    end

    context "when an existing coverage comment is found" do
      let(:existing_comment) do
        { id: 777, user: { login: "operator" }, body: "#{SyrusCoverage::PrCommentFormatter::MARKER}\nold content" }
      end
      let(:comments) { [ existing_comment ] }

      it "updates the existing comment instead of creating a new one" do
        handler.call
        expect(a_request(:patch, update_url)).to have_been_made
        expect(requests).not_to include(:post)
      end

      it "ignores a foreign comment containing the marker" do
        comments.unshift(existing_comment.merge(id: 666, user: { login: "reviewer" }))

        handler.call
        expect(a_request(:patch, update_url)).to have_been_made
        expect(requests).not_to include(:post)
      end

      it "posts a new comment when updating the owned comment fails" do
        stub_request(:patch, update_url).to_return(status: 403)
        handler.call
        expect(a_request(:patch, update_url)).to have_been_made
        expect(requests.count(:post)).to eq(1)
      end
    end

    context "when listing PR comments fails" do
      let(:list_status) { 500 }

      it "falls back to posting a new comment" do
        handler.call
        expect(requests).to include(:list)
        expect(requests.count(:post)).to eq(1)
      end
    end
  end
end
