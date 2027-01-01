require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Kubernetes cluster navigation", type: :request do
  include_context "navigation metadata for functional requests"

  let(:user) { Factories.user(global_role: "admin") }
  let(:plugin) { PluginRecord.find_by!(name: "k8s_cluster") }
  let(:provider_id) { "k8s_cluster.clusters" }
  let(:owner_id) { provider_id }
  let(:query) { "east" }
  let!(:cluster) { Factories.kubernetes_cluster(label: "East", token: "private-token") }
  let(:target_id) { "entity:k8s_cluster.cluster:#{cluster.id}" }
  let(:canonical_url) { "/k8s_clusters/#{cluster.id}" }

  before do
    plugin.update!(enabled: true)
    sign_in_as(user)
  end

  def catalog = Navigation::Catalog.new(user)
  def dispatch(**options) = Navigation::Dispatch.new(catalog, options)

  it_behaves_like "a saved navigation destination", "k8s_cluster"
  include_examples "a navigation provider"

  it "prioritizes exact labels within the limit and treats wildcards literally" do
    Factories.kubernetes_cluster(label: "A_East")
    expect(dispatch(limit: 1).search(provider_id, query)[:targets]).to contain_exactly(
      include(id: target_id, category: "all", matchKind: "exact")
    )
    expect(dispatch.search(provider_id, "_")[:targets].pluck(:title)).to eq([ "A_East" ])
    expect(dispatch(category: "jobs").search(provider_id, query)[:targets]).to be_empty
  end

  it "resolves duplicate names with localized context and refreshes renamed or removed records" do
    other = Factories.kubernetes_cluster(label: cluster.label)
    ids = [ target_id, "entity:k8s_cluster.cluster:#{other.id}" ]
    I18n.with_locale(:de) do
      targets = dispatch.resolve(ids + [ "#{target_id}junk" ])[:targets]
      expect(targets.pluck(:id)).to eq(ids)
      expect(targets.pluck(:subtitle).uniq.size).to eq(2)
      expect(targets).to all(include(breadcrumbs: [ "K8s-Cluster" ], parentId: "page:k8s_cluster.clusters:global"))
    end
    cluster.destroy!
    other.update!(label: "West")
    expect(dispatch.resolve(ids)[:targets]).to contain_exactly(include(id: ids.last, title: "West"))
  end

  it "excludes connection data and credential material from matching and saved targets" do
    unsafe = Factories.kubernetes_cluster(label: "https://user:password@east.example.org")
    pasted_token = Factories.kubernetes_cluster(label: "East eyJhbGciOi.payload.signature")
    expect(dispatch.search(provider_id, "example.com")[:targets]).to be_empty
    expect(dispatch.search(provider_id, "private-token")[:targets]).to be_empty
    expect(dispatch.search(provider_id, query)[:targets].pluck(:id)).to eq([ target_id ])
    unsafe_ids = [ unsafe, pasted_token ].map { |record| "entity:k8s_cluster.cluster:#{record.id}" }
    targets = dispatch.resolve([ target_id, *unsafe_ids ])[:targets]
    expect(targets.pluck(:id)).to eq([ target_id ])
    expect(targets.to_json).not_to match(/example.com|private-token|password/)
  end

  it "omits bootstrap tokens and pasted credential flags from search and saved targets", :aggregate_failures do
    labels = [
      "East --token abcdef.0123456789abcdef",
      "East abcdef.0123456789abcdef",
      "East --token opaque-value",
      "East --password opaque-value"
    ]
    ids = labels.map { |label| "entity:k8s_cluster.cluster:#{Factories.kubernetes_cluster(label:).id}" }
    safe = Factories.kubernetes_cluster(label: "East Coast")
    safe_id = "entity:k8s_cluster.cluster:#{safe.id}"

    expect(dispatch.search(provider_id, query)[:targets].pluck(:id)).to contain_exactly(target_id, safe_id)
    expect(dispatch.resolve([ *ids, safe_id ])[:targets].pluck(:id)).to eq([ safe_id ])
  end

  it "skips unsafe prefix matches before applying a small result limit" do
    Factories.kubernetes_cluster(label: "West:6443")
    west = Factories.kubernetes_cluster(label: "Western")
    expect(dispatch(limit: 1).search(provider_id, "west")[:targets]).to contain_exactly(
      include(title: west.label, matchKind: "prefix")
    )
  end

  it "denies delegated access even for an admin's invocation" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = Syrus::Host::McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/resolve", params: { scope: catalog.as_json[:scope], ids: [ target_id ] },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "rejects stale scopes and withholds discovery and saved targets after losing admin access" do
    scope = catalog.as_json[:scope]
    Factories.user(global_role: "admin")
    user.update!(global_role: "user")
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(dispatch.search(provider_id, query)[:targets]).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end

  it "withdraws the owner when disabled or unloaded" do
    expect(catalog.owner(target_id)).to be_present
    plugin.update!(enabled: false)
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    plugin.update!(enabled: true)
    expect(catalog.owner(target_id)).to be_present
    Syrus::PluginRegistry.reset!
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end
end
