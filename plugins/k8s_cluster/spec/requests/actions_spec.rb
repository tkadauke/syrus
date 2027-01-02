require "rails_helper"

RSpec.describe "k8s_cluster actions", type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:plugin) { PluginRecord.find_by!(name: "k8s_cluster") }

  before do
    plugin.update!(enabled: true)
    sign_in_as(admin)
  end

  def read(operation = "discover", account: admin.id, **params)
    body = { provider: "k8s_cluster.clusters", account:, route: "/", selection: [], query: "" }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "rejects a different account or a repointed cluster before reading resources" do
    cluster = Factories.kubernetes_cluster(label: "West")
    base = "/api/v1/app/admin/kubernetes_clusters"
    get base, params: { account: admin.id }
    row = response.parsed_body.fetch("kubernetes_clusters").find { |item| item["id"] == cluster.id }
    guard = { account: admin.id, revision: row.fetch("revision") }
    get "#{base}/#{cluster.id}/namespaces", params: guard.merge(account: admin.id + 1)
    expect(response).to have_http_status(:conflict)
    cluster.update!(api_server_url: "https://replacement.invalid")
    %w[namespaces pods events pods/web/logs].each do |resource|
      get "#{base}/#{cluster.id}/#{resource}", params: guard.merge(namespace: "qa")
      expect(response).to have_http_status(:conflict)
    end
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

  it "disambiguates cluster names without credentials and rejects changes before testing" do
    cluster = Factories.kubernetes_cluster(label: "West", token: "private-token")
    other = Factories.kubernetes_cluster(label: "West")
    choices = read("lookup", command: "test", query: "west")
    expect(choices.pluck("id")).to contain_exactly(cluster.id.to_s, other.id.to_s)
    expect(choices.pluck("label").uniq.size).to eq(2)
    expect(choices.to_json).not_to include("private-token")
    target = choices.find { |row| row["id"] == cluster.id.to_s }
    expect(read(current: target).pluck("key")).to include("test")
    focus = { type: "cluster_resource", id: "worker", revision: "#{cluster.id}/pod/api" }
    expect(read(current: target, focus:).pluck("key")).to include("copy")
    expect(read(current: target, focus: focus.merge(revision: "#{other.id}/pod/api")).pluck("key")).not_to include("copy")
    cluster.update!(label: "East")
    expect(read(current: target).pluck("key")).not_to include("test")
    post "/api/v1/app/admin/kubernetes_clusters/#{cluster.id}/test",
      params: { account: admin.id, revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
  end
end
