require "rails_helper"

RSpec.describe "App API job source browser", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let_it_be(:job) { Factories.job(repository: repo, issue_number: 42, branch_name: "syrus/issue-42") }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)

  it "returns a source error without touching GitHub when credentials are missing" do
    user.update!(github_token: nil)

    job
    expect {
      get "/api/v1/app/jobs/#{job.id}/source"
    }.not_to change { FakeRepositoryContentProvider.calls.dup }
    expect(a_request(:any, %r{https://api\.github\.com/})).not_to have_been_made

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["job_id"]).to eq(job.id)
    expect(body["source_error"]).to eq(I18n.t("api.jobs.errors.github_token_required"))
    expect(body["tree_items"]).to eq([])
    expect(body["file"]).to be_nil
    expect(body.dig("paths", "app_source_path")).to eq("/api/v1/app/jobs/#{job.id}/source")
  end

  it "serves preview fixture file content in development without repository credentials" do
    user.update!(github_token: nil)
    job.update!(
      branch_name: nil,
      diff_fixture: {
        "head_sha" => "fixture-head",
        "merge_base_sha" => "fixture-base",
        "branch_commits" => [
          { "sha" => "fixture-head", "short_sha" => "fixture", "message" => "Fixture head", "date" => "2026-05-01T12:00:00Z" }
        ],
        "source_files" => {
          "head" => {
            "app/frontend/routes/Dashboard.tsx" => "line 1\nline 2\nline 3\n"
          }
        }
      }
    )
    allow(Rails.env).to receive(:development?).and_return(true)
    expect {
      get "/api/v1/app/jobs/#{job.id}/source", params: { ref: "fixture-head", path: "app/frontend/routes/Dashboard.tsx" }
    }.not_to change { FakeRepositoryContentProvider.calls.dup }
    expect(a_request(:any, %r{https://api\.github\.com/})).not_to have_been_made

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["source_error"]).to be_nil
    expect(body["file_error"]).to be_nil
    expect(body["selected_ref"]).to eq("fixture-head")
    expect(body["tree_items"]).to contain_exactly(include("path" => "app", "name" => "app", "type" => "directory"))
    expect(body["file"]).to include(
      "path" => "app/frontend/routes/Dashboard.tsx",
      "content" => "line 1\nline 2\nline 3\n",
      "truncated" => false
    )
    expect(response.headers["Cache-Control"]).not_to include("immutable")
  end

  it "returns refs, compact tree items, and selected file content" do
    user.update!(github_token: "ghp_test_token")
    commit_sha = "deadbeef12345678"

    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: commit_sha, message: "Change user model", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_content(repo, ref: commit_sha, files: {
      "app/models/user.rb" => "class User\nend\n",
      "app/frontend/routes/Chat.tsx" => "x" * 256,
      "README.md" => "x" * 128
    })

    get "/api/v1/app/jobs/#{job.id}/source", params: { path: "app/models/user.rb" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["selected_ref"]).to eq(commit_sha)
    expect(body["merge_base_sha"]).to eq("aabbccdd1234567")
    expect(body["branch_commits"]).to contain_exactly(include(
      "sha" => commit_sha,
      "short_sha" => "deadbee",
      "message" => "Change user model",
      "date" => "2026-05-01T12:00:00Z"
    ))
    expect(body["tree_path"]).to eq("")
    expect(body["tree_items"]).to contain_exactly(
      include("path" => "app", "name" => "app", "type" => "directory"),
      include("path" => "README.md", "name" => "README.md", "language" => "markdown", "size" => 128, "type" => "file")
    )
    expect(body["tree_truncated"]).to eq(false)
    expect(body["source_error"]).to be_nil
    expect(body["file_error"]).to be_nil
    expect(body["file"]).to include(
      "path" => "app/models/user.rb",
      "name" => "user.rb",
      "language" => "ruby",
      "content" => "class User\nend\n",
      "size" => 15,
      "truncated" => false
    )

    get "/api/v1/app/jobs/#{job.id}/source", params: { ref: commit_sha, tree_path: "app/models" }

    directory = parse_body
    expect(directory["tree_path"]).to eq("app/models")
    expect(directory["tree_items"]).to contain_exactly(
      include("path" => "app/models/user.rb", "name" => "user.rb", "language" => "ruby", "size" => 15, "type" => "file")
    )
    expect(FakeRepositoryContentProvider.calls.select { |call| call.first == :children }.map(&:last)).to include("", "app/models")
    expect(FakeRepositoryContentProvider.calls.map(&:first)).not_to include(:tree)
  end

  it "loads selected file content separately with an immutable resolved-revision cache" do
    user.update!(github_token: "ghp_test_token")
    job.update!(branch_name: nil)
    sha = "a" * 40
    stub_repository_content(repo, ref: sha, files: { "README.md" => "hello\n" })

    get "/api/v1/app/jobs/#{job.id}/source_file", params: { ref: sha, path: "README.md" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["file"]).to include("path" => "README.md", "content" => "hello\n")
    expect(parse_body).not_to have_key("tree_items")
    expect(response.headers["Cache-Control"]).to include("immutable")
    etag = response.headers.fetch("ETag")

    get "/api/v1/app/jobs/#{job.id}/source_file", params: { ref: sha, path: "README.md" }, headers: { "If-None-Match" => etag }
    expect(response).to have_http_status(:not_modified)
  end

  it "revalidates moving refs instead of caching their URLs as immutable" do
    user.update!(github_token: "ghp_test_token")
    job.update!(branch_name: nil)
    stub_repository_content(repo, files: { "README.md" => "hello\n" })

    get "/api/v1/app/jobs/#{job.id}/source_file", params: { ref: "main", path: "README.md" }

    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).not_to include("immutable")
  end

  it "reports a missing file without failing the tree" do
    user.update!(github_token: "ghp_test_token")
    job.update!(branch_name: nil)
    stub_repository_content(repo, files: { "README.md" => "hi" })

    get "/api/v1/app/jobs/#{job.id}/source", params: { path: "gone.rb" }

    body = parse_body
    expect(body["tree_items"].map { |item| item["path"] }).to eq([ "README.md" ])
    expect(body).to include("file" => nil, "file_error" => be_present, "source_error" => nil)
  end

  it "lists root children even when the recursive repository tree is truncated" do
    user.update!(github_token: "ghp_test_token")
    job.update!(branch_name: nil)
    stub_repository_content(repo, files: { "README.md" => "hi" }, truncated_tree: true)

    get "/api/v1/app/jobs/#{job.id}/source"

    body = parse_body
    expect(body["tree_truncated"]).to be(false)
    expect(body["tree_items"].map { |item| item["path"] }).to eq([ "README.md" ])
    expect(body["source_error"]).to be_nil
  end

  it "shows a source error when the repository cannot be read" do
    user.update!(github_token: "ghp_test_token")
    job.update!(branch_name: nil)
    failure = RepositoryContent::Unavailable.new("rate limited")
    stub_repository_content_failure(repo, failure)

    get "/api/v1/app/jobs/#{job.id}/source"

    expect(parse_body).to include("source_error" => include(failure.message), "tree_items" => [], "file" => nil)
  end

  it "uses the default branch without comparing when the job has no branch" do
    user.update!(github_token: "ghp_test_token")
    job.update!(branch_name: nil)
    stub_repository_content(repo, files: { "README.md" => "x" * 64 })

    get "/api/v1/app/jobs/#{job.id}/source"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["selected_ref"]).to eq("main")
    expect(body["tree_items"]).to contain_exactly(include("path" => "README.md", "language" => "markdown"))
    expect(FakeRepositoryContentProvider.calls.map(&:first)).not_to include(:history)
  end

  it "does not expose another user's job" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job(repository: other_repo, issue_number: 99)

    get "/api/v1/app/jobs/#{other_job.id}/source"

    expect(response).to have_http_status(:not_found)
  end
end
