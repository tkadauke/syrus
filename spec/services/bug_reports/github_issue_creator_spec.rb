require "rails_helper"

RSpec.describe BugReports::GithubIssueCreator do
  let(:user) { Factories.user(github_token: "ghp_pat_token") }

  before do
    AppSetting.current.update!(report_issue_repo_slug: "upstream-org/syrus")
  end

  def screenshot_io
    Rack::Test::UploadedFile.new(
      StringIO.new("\x89PNG\r\nfakedata"),
      "image/png",
      original_filename: "shot.png"
    )
  end

  def fake_issue_url
    "https://github.com/upstream-org/syrus/issues/77"
  end

  # Stub upload_issue_asset on all GithubClient instances created during the
  # example. Returns the given URL (or nil to simulate upload failure).
  def stub_upload(url)
    allow_any_instance_of(GithubClient).to receive(:upload_issue_asset).and_return(url)
  end

  def stub_issue_create(body_matcher: anything)
    stub_request(:post, "https://api.github.com/repos/upstream-org/syrus/issues")
      .with(body: body_matcher)
      .to_return(
        status: 201,
        headers: { "Content-Type" => "application/json" },
        body: { number: 77, html_url: fake_issue_url }.to_json
      )
  end

  describe "upload client selection" do
    before do
      stub_request(:get, "https://api.github.com/repos/upstream-org/syrus/git/refs/heads/bug-report-media")
        .to_return_json(body: { object: { sha: "a" * 40 } })
    end

    def stub_asset(token)
      stub_request(:put, %r{/repos/upstream-org/syrus/contents/bug-report-attachments/[^/]+/shot.png})
        .with(headers: { "Authorization" => "token #{token}" })
        .to_return_json(status: 201, body: { content: { name: "shot.png" } })
    end

    context "when a Repository record exists for the report slug with an active installation" do
      let!(:target_repo) do
        Factories.repository(user: Factories.user, owner: "upstream-org", name: "syrus")
      end
      let!(:installation) do
        inst = Factories.installation(
          user: target_repo.user,
          cached_token: "ghs_install_token",
          cached_token_expires_at: 1.hour.from_now
        )
        target_repo.update!(installation: inst)
        inst
      end
      it "uses the installation-backed client for asset uploads" do
        upload = stub_asset("ghs_install_token")
        stub_issue_create

        BugReports::GithubIssueCreator.new(user: user).call(
          title: "T", description: "D", screenshot: screenshot_io
        )

        expect(upload).to have_been_requested
      end

      it "still uses the PAT-backed client for issue creation" do
        stub_asset("ghs_install_token")
        issue = stub_issue_create.with(headers: { "Authorization" => "token ghp_pat_token" })

        BugReports::GithubIssueCreator.new(user: user).call(
          title: "T", description: "D", screenshot: screenshot_io
        )

        expect(issue).to have_been_requested
      end
    end

    context "when no Repository record exists for the report slug" do
      it "uses the PAT-backed client for asset uploads" do
        upload = stub_asset("ghp_pat_token")
        stub_issue_create

        BugReports::GithubIssueCreator.new(user: user).call(
          title: "T", description: "D", screenshot: screenshot_io
        )

        expect(upload).to have_been_requested
      end
    end
  end

  describe "#call" do
    it "returns github_token_required when the user has no GitHub token" do
      tokenless = Factories.user
      result = BugReports::GithubIssueCreator.new(user: tokenless).call(
        title: "T", description: "D"
      )
      expect(result.error_code).to eq("github_token_required")
      expect(result.issue_url).to be_nil
    end

    it "embeds the screenshot as a markdown image when upload succeeds" do
      url = "https://raw.githubusercontent.com/upstream-org/syrus/bug-report-media/bug-report-attachments/uuid/shot.png"
      stub_upload(url)
      issue_stub = stub_issue_create(
        body_matcher: hash_including("body" => "Details.\n\n![Screenshot](#{url})")
      )

      BugReports::GithubIssueCreator.new(user: user).call(
        title: "T", description: "Details.", screenshot: screenshot_io
      )

      expect(issue_stub).to have_been_requested
    end

    it "uses a fallback note in the body when screenshot upload fails" do
      stub_upload(nil)
      issue_stub = stub_issue_create(
        body_matcher: hash_including(
          "body" => "Details.\n\n_Attachment could not be uploaded automatically. Please attach it manually._"
        )
      )

      BugReports::GithubIssueCreator.new(user: user).call(
        title: "T", description: "Details.", screenshot: screenshot_io
      )

      expect(issue_stub).to have_been_requested
    end

    it "embeds additional attachments as a markdown list" do
      shot_url = "https://raw.githubusercontent.com/upstream-org/syrus/bug-report-media/bug-report-attachments/uuid1/shot.png"
      log_url  = "https://raw.githubusercontent.com/upstream-org/syrus/bug-report-media/bug-report-attachments/uuid2/log.txt"
      allow_any_instance_of(GithubClient).to receive(:upload_issue_asset).and_return(shot_url, log_url)
      issue_stub = stub_issue_create(
        body_matcher: hash_including(
          "body" => "Details.\n\n![Screenshot](#{shot_url})\n\n- [log.txt](#{log_url})"
        )
      )

      log_file = Rack::Test::UploadedFile.new(StringIO.new("log content"), "text/plain", original_filename: "log.txt")
      BugReports::GithubIssueCreator.new(user: user).call(
        title: "T", description: "Details.", screenshot: screenshot_io, attachments: [ log_file ]
      )

      expect(issue_stub).to have_been_requested
    end

    it "returns github_error when Octokit raises on issue creation" do
      stub_upload(nil)
      stub_request(:post, "https://api.github.com/repos/upstream-org/syrus/issues")
        .to_return(status: 422, headers: { "Content-Type" => "application/json" },
                   body: { message: "Validation Failed" }.to_json)

      result = BugReports::GithubIssueCreator.new(user: user).call(title: "T", description: "D")
      expect(result.error_code).to eq("github_error")
      expect(result.issue_url).to be_nil
    end
  end
end
