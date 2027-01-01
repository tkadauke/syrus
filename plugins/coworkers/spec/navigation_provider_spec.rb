require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Coworker navigation", type: :request do
  let(:user) { Factories.user(global_role: "admin") }
  let(:other) { Factories.user(global_role: "user") }
  let(:plugin) { PluginRecord.find_by!(name: "coworkers") }
  let(:provider_id) { "coworkers.profiles" }
  let(:owner_id) { provider_id }
  let(:query) { "Maya" }
  let!(:profile) { coworker("maya_qa") }
  let(:target_id) { "entity:coworkers.coworker:#{profile.id}" }
  let(:canonical_url) { "/coworkers/#{profile.id}" }

  before { plugin.update!(enabled: true) }

  def coworker(handle, owner: user, name: "Maya")
    Coworkers::Coworker.create!(owner_user: owner, name:, handle:, workspace_repo: "https://github.com/private/workspace.git")
  end

  include_context "navigation provider requests"

  def dispatch(**options) = Navigation::Dispatch.new(Navigation::Catalog.new(user), options)
  def search(text, **options) = dispatch(**options).search(provider_id, text).fetch(:targets)
  def resolve(*ids) = dispatch.resolve(ids).fetch(:targets)

  it_behaves_like "a saved navigation destination", "coworkers"
  include_examples "a navigation provider"

  it "finds display names independently of handles in the signed-in user's locale" do
    # Allow cold provider lookups on loaded workers while testing search results.
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
    user.update!(locale: "la")
    sign_in_as(user)
    profile.update!(name: "Ada Lovelace")
    scope = navigation_manifest.fetch("scope")
    post "/api/v1/app/navigation/search", params: { scope:, provider: provider_id, query: "LOVE" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to contain_exactly(
      include("id" => target_id, "title" => "Ada Lovelace", "breadcrumbs" => [ "Collegae" ])
    )
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to contain_exactly(include("id" => target_id, "breadcrumbs" => [ "Collegae" ]))
    expect(search("@love")).to be_empty
  end

  it "matches Unicode display names across case changes and ranks them before limiting" do
    profile.update!(name: "Élodie")
    coworker("design", name: "A team with élodie")

    expect(search("Élodie", limit: 1)).to contain_exactly(include(id: target_id, matchKind: "exact"))
    expect(search("élODIE", limit: 1)).to contain_exactly(include(id: target_id, matchKind: "exact"))
    expect(search("élo", limit: 1)).to contain_exactly(include(id: target_id, matchKind: "prefix"))
  end

  it "distinguishes duplicate names by current handle and exposes only public profile data" do
    sibling = coworker("maya-design")
    expect(search("mAyA")).to contain_exactly(
      include(id: target_id, title: "Maya", subtitle: "@maya_qa", matchKind: "exact"),
      include(url: "/coworkers/#{sibling.id}", subtitle: "@maya-design")
    )
    expect(search(" @MAYA_Q ")).to eq([ {
      owner: owner_id, id: target_id, category: "all", url: canonical_url,
      title: "Maya", subtitle: "@maya_qa", matchKind: "prefix", icon: "team",
      parentId: "page:coworkers.index:global", breadcrumbs: [ "Coworkers" ]
    } ])
    expect(search("private")).to be_empty
    expect(search(query, category: "jobs")).to be_empty
  end

  it "ranks exact bare handles before partial names within the limit and escapes wildcards" do
    coworker("mayaxqa", name: "A maya_qa project")
    expect(search("maya_qa", limit: 1)).to contain_exactly(include(id: target_id, matchKind: "exact"))
    expect(search("@maya_")).to contain_exactly(include(id: target_id))
    expect(search("%")).to be_empty
    expect(search("@")).to be_empty
  end

  it "resolves a batch after renames and drops missing and malformed identities" do
    sibling = coworker("maya-design")
    ids = search(query).pluck(:id)
    profile.update!(name: "Lena", handle: "lena-qa")
    expect(search("@maya_qa")).to be_empty
    I18n.with_locale(:de) do
      expect(resolve(*ids, "#{target_id}x")).to contain_exactly(
        include(id: target_id, title: "Lena", subtitle: "@lena-qa", breadcrumbs: [ "Mitarbeiter" ]),
        include(url: "/coworkers/#{sibling.id}")
      )
    end
    sibling.destroy!
    expect(resolve(*ids)).to contain_exactly(include(id: target_id))
  end

  it "applies the detail page's owner scope even for admins and rechecks saved targets" do
    coworker("maya-secret", owner: other)
    expect(search(query)).to contain_exactly(include(id: target_id))
    profile.update!(owner_user: other)
    expect(resolve(target_id)).to be_empty
    expect(search(query)).to be_empty
  end

  it "withdraws discovery and saved destinations when disabled or unloaded" do
    expect(resolve(target_id)).to contain_exactly(include(id: target_id))
    plugin.update!(enabled: false)
    expect(search(query)).to be_empty
    expect(resolve(target_id)).to be_empty
    plugin.update!(enabled: true)
    Syrus::PluginRegistry.reset!
    expect(search(query)).to be_empty
    expect(resolve(target_id)).to be_empty
  end

  it "rejects delegated invocation credentials for saved profiles" do
    sign_in_as(user)
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/resolve", params: { scope: navigation_manifest.fetch("scope"), ids: [ target_id ] },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end
end
