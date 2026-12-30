require "rails_helper"

RSpec.describe Steps::DependencyAuditPrComment do
  let(:job) { Factories.job(user: Factories.user(github_handle: "operator", github_token: "ghp_operator_token")) }
  let(:workflow) { job.workflows.last }
  let(:step) do
    workflow.steps.create!(kind: "dependency_audit_pr_comment", position: 99)
  end
  let(:run) do
    Factories.run(job: job, step: step, trigger_kind: workflow.trigger_kind,
                  state: "running", iteration: step.iteration)
  end
  let(:handler) { described_class.new(run) }

  let(:pr_comment_body) do
    "#{DependencyAuditReport::PrCommentFormatter::MARKER}\n## Dependency Vulnerability Scan\n\nsomething flagged"
  end
  let(:repo_url) { "https://api.github.com/repos/#{job.repository.slug}" }
  let(:comments_url) { "#{repo_url}/issues/42/comments" }
  let(:comment_listing) { %r{\A#{Regexp.escape(comments_url)}(?:\?.*)?\z} }
  let(:owned_url) { "#{repo_url}/issues/comments/777" }
  let(:json_headers) { { "Content-Type" => "application/json" } }

  def expect_no_comments
    handler.call
    expect(WebMock).not_to have_requested(:post, %r{/issues/\d+/comments})
    expect(WebMock).not_to have_requested(:patch, %r{/issues/comments/\d+})
  end

  context "when the dependency_audit artifact has no pr_comment_body" do
    before { job.update!(pr_number: 42) }

    it "skips without calling the GitHub API" do
      workflow.set_artifact!("dependency_audit", {})
      expect_no_comments
      expect(WebMock).not_to have_requested(:get, comment_listing)
    end

    it "skips gracefully when no artifact was set at all (no lockfile changed)" do
      expect_no_comments
    end

    it "skips gracefully when the scan was clean" do
      workflow.set_artifact!("dependency_audit", { "results" => [ { "ecosystem" => "Ruby", "clean" => true } ] })
      expect_no_comments
    end
  end

  context "when pr_comment_body is set but no PR exists" do
    before do
      workflow.set_artifact!("dependency_audit", { "pr_comment_body" => pr_comment_body })
    end

    it "skips when job has no pr_number" do
      expect_no_comments
    end
  end

  context "when pr_comment_body is set and PR exists" do
    let(:comments) { [] }

    before do
      job.update!(pr_number: 42)
      workflow.set_artifact!("dependency_audit", { "pr_comment_body" => pr_comment_body })
      stub_request(:get, comment_listing).to_return(body: comments.to_json, headers: json_headers)
      stub_request(:post, comments_url).to_return(status: 201, body: "{}", headers: json_headers)
    end

    context "when no existing dependency audit comment is found" do
      it "creates a new comment" do
        handler.call
        expect(WebMock).to have_requested(:post, comments_url).with(body: { body: pr_comment_body })
      end

      it "uses the Job authorship credential when an App installation is active" do
        installation = Factories.installation(user: job.user)
        job.repository.update!(installation: installation)
        job.update!(credential_mode: "pat")

        handler.call
        expect(WebMock).to have_requested(:post, comments_url).with(headers: { "Authorization" => "token ghp_operator_token" })
      end
    end

    context "when an existing dependency audit comment is found" do
      let(:existing_comment) do
        { id: 777, user: { login: "operator" }, body: "#{DependencyAuditReport::PrCommentFormatter::MARKER}\nold content" }
      end
      let(:comments) { [ existing_comment ] }

      before do
        stub_request(:patch, owned_url).to_return(body: "{}", headers: json_headers)
      end

      it "updates the existing comment instead of creating a new one" do
        handler.call
        expect(WebMock).to have_requested(:patch, owned_url).with(body: { body: pr_comment_body })
        expect(WebMock).not_to have_requested(:post, comments_url)
      end

      it "ignores a foreign comment containing the marker" do
        foreign = existing_comment.merge(id: 666, user: { login: "reviewer" })
        stub_request(:get, comment_listing).to_return(body: [ foreign, existing_comment ].to_json, headers: json_headers)

        handler.call
        expect(WebMock).to have_requested(:patch, owned_url).with(body: { body: pr_comment_body })
        expect(WebMock).not_to have_requested(:patch, "#{repo_url}/issues/comments/666")
      end

      it "posts a new comment when updating the owned comment fails" do
        stub_request(:patch, owned_url).to_return(status: 403)

        handler.call
        expect(WebMock).to have_requested(:patch, owned_url)
        expect(WebMock).to have_requested(:post, comments_url).with(body: { body: pr_comment_body })
      end
    end

    context "when pr_issue_comments raises an error" do
      it "falls back to posting a new comment" do
        stub_request(:get, comment_listing).to_return(status: 503)

        handler.call
        expect(WebMock).to have_requested(:get, comment_listing).at_least_once
        expect(WebMock).to have_requested(:post, comments_url).with(body: { body: pr_comment_body })
      end
    end
  end
end
