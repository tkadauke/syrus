require "rails_helper"

RSpec.describe "build_cache actions", type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:plugin) { PluginRecord.find_by!(name: "build_cache") }

  before do
    plugin.update!(enabled: true)
    sign_in_as(admin)
  end

  def read(operation = "discover", account: admin.id, **params)
    body = { provider: "build_cache.cache", account:, route: "/", selection: [], query: "" }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "withdraws commands on disablement or loss of administrator access" do
    expect(read).to be_present
    member = Factories.user(global_role: "user")
    sign_in_as(member)
    expect(read(account: member.id)).to eq([])
    plugin.update!(enabled: false)
    read(account: member.id)
    expect(response).to have_http_status(:conflict)
  end

  it "blocks an already selected cancellation when the plugin is disabled" do
    request = BuildCache::ClearRequest.create!(scope: "xcode_local", reason: "cleanup", user: admin)
    target = read("lookup", command: "cancel").sole
    plugin.update!(enabled: false)
    post "/api/v1/app/admin/build_cache/clear_requests/#{request.id}/cancel",
      params: { account: admin.id, revision: target.fetch("revision") }, as: :json
    expect(response).not_to be_successful
    expect(request.reload).to be_pending
  end

  it "cancels only the chosen pending request and leaves its replacement alone" do
    request = BuildCache::ClearRequest.create!(scope: "xcode_local", reason: "cleanup", user: admin)
    expect(read).to include(include("key" => "request", "disabled" => be_present))
    target = read("lookup", command: "cancel").sole
    path = "/api/v1/app/admin/build_cache/clear_requests/#{request.id}/cancel"
    guard = { account: admin.id, revision: target.fetch("revision") }
    post path, params: guard.merge(revision: "old"), as: :json
    expect(response).not_to be_successful
    expect(request.reload).to be_pending
    post path, params: guard, as: :json
    expect(request.reload).to be_cancelled
    replacement = BuildCache::ClearRequest.create!(scope: "xcode_local", reason: "later", user: admin)
    expect(read(current: target).pluck("key")).not_to include("confirm", "cancel")
    post path, params: guard, as: :json
    expect(response).not_to be_successful
    expect(replacement.reload).to be_pending
  end

  it "scopes settings to active repositories and rejects a stale edit" do
    repo = Factories.repository(user: admin)
    target = read("lookup", command: "settings", query: "#{repo.owner}/#{repo.name}").find { |row| row["id"] == repo.id.to_s }
    path = "/api/v1/app/repositories/#{repo.id}/build_cache_settings"
    guard = { account: admin.id, revision: target.fetch("revision") }
    get path, params: guard
    expect(response.parsed_body).to include("repository" => "#{repo.owner}/#{repo.name}", "basedirs_safe" => false)
    patch path, params: guard.merge(basedirs_safe: true), as: :json
    expect(response).to be_successful
    patch path, params: guard.merge(basedirs_safe: false), as: :json
    expect(response).to have_http_status(:conflict)
    expect(BuildCache::RepositorySettings.basedirs_safe_for?(repo)).to be(true)
  end
end
