require "rails_helper"

RSpec.describe "Repository actions", type: :request do
  let!(:bootstrap_admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let!(:repo) { Factories.repository(user:) }

  before { sign_in_as(user) }

  def read(command = nil, **options)
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", as: :json,
      params: { provider: "core.repositories", account: user.id, route: "/", selection: [], command:, query: "" }.merge(options)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "scopes choices to the operation and refuses stale current targets" do
    other = Factories.repository
    other.repository_memberships.create!(user:, role: "read")
    expect(read("copyLink").pluck("label")).to contain_exactly(repo.slug, other.slug)
    expect(read("archive").pluck("label")).to eq([ repo.slug ])
    target = read("copyLink", query: other.slug).first.except("label")
    expect(read(current: target).pluck("key")).to include("copyLink", "preferences", "chat")
    expect(read(current: target).pluck("key") & %w[archive grant job]).to be_empty
    repo.archive!
    expect(read("restore").pluck("label")).to eq([ repo.slug ])
    other.touch
    expect(read(current: target).pluck("key")).not_to include("copyLink")
  end

  it "only offers role changes when a member can be changed without losing the last admin" do
    expect(read("role")).to be_empty
    repo.repository_memberships.create!(user: Factories.user, role: "read")
    expect(read("role").pluck("id")).to eq([ repo.id.to_s ])
  end

  it "rejects outdated repository changes and honors an approved archive" do
    target = read("archive").first
    path = "/api/v1/app/repositories/#{repo.id}/archive"
    post path, params: { account: user.id, action_revision: "old" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(repo.reload).not_to be_archived
    post path, params: { account: user.id, action_revision: target["revision"] }, as: :json
    expect(repo.reload).to be_archived
  end

  it "explains running operations and never stops a replacement preview" do
    preview = repo.preview_environments.create!(state: "running")
    target = read("stopPreview").first.except("label")
    RepositoryExecutionProbe.claim!(repository: repo, requested_by: user)
    rows = read(current: target).index_by { |row| row.fetch("key") }
    expect(rows.dig("startPreview", "disabled")).to be_present
    expect(rows.dig("probe", "disabled")).to be_present
    preview.destroy!
    replacement = repo.preview_environments.create!(state: "running")
    delete "/api/v1/app/repositories/#{repo.id}/preview", params: { account: user.id, action_revision: target.fetch("revision") }
    expect(response).to have_http_status(:conflict)
    expect(replacement.reload).to be_running
  end

  it "limits overrides to the latest blocked probe and final approvers to final review" do
    probe = RepositoryExecutionProbe.create!(repository: repo, requested_by: user, status: "blocked", result: {})
    expect(read("override").pluck("id")).to eq([ repo.id.to_s ])
    probe.update!(warning_override: true)
    expect(read("override")).to be_empty
    expect(read("addApprover")).to be_empty
    repo.update!(review_policy: "final_say")
    expect(read("addApprover").pluck("id")).to eq([ repo.id.to_s ])
  end

  it "does not invert a personal queue twice when the same confirmation arrives again" do
    expect(read.pluck("key")).to include("pauseQueue")
    pause = { account: user.id, expected_paused: false, confirmed: true }
    post "/api/v1/app/dashboard/landing_pause", params: pause, as: :json
    expect(user.reload).to be_landing_paused
    post "/api/v1/app/dashboard/landing_pause", params: pause, as: :json
    expect(response).to have_http_status(:conflict)
    expect(read.pluck("key")).to include("resumeQueue")
  end
end
