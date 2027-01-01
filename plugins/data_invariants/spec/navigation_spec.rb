require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Data Invariants navigation", type: :request do
  include_context "navigation metadata for functional requests"

  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:plugin) { PluginRecord.find_by!(name: "data_invariants") }
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "syrus") }
  let(:rule) { target.rules.create!(name: "billing/Owners") }
  let(:provider_id) { "data_invariants.rules" }
  let(:owner_id) { provider_id }
  let(:target_id) { "entity:data_invariants.rule:#{rule.id}" }
  let(:canonical_url) { "/data_invariants/rules/#{rule.id}" }
  let(:query) { "owners" }
  let!(:grant) { rule.view_grants.create!(user_id: user.id, resource: "rules") }

  before do
    PluginRecord.find_by!(name: "credential_store").update!(enabled: true)
    plugin.update!(enabled: true)
    sign_in_as(user)
  end

  def catalog = Navigation::Catalog.new(user)
  def service(**params) = Navigation::Dispatch.new(catalog, params)
  def search(term, **params) = service(**params).search(provider_id, term).fetch(:targets)
  def resolve(*ids) = service.resolve(ids).fetch(:targets)

  it_behaves_like "a saved navigation destination", "data_invariants"
  include_examples "a navigation provider"

  it "rejects delegated invocation tokens even for a rule visible to the account" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/resolve", params: { scope: catalog.as_json[:scope], ids: [ target_id ] },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "applies access before limiting results and distinguishes identical names across targets" do
    hidden = target.rules.create!(name: "Owners")
    hidden.view_grants.create!(user_id: user.id, resource: "violations")
    expect(search(query, limit: 1).pluck(:id)).to eq([ target_id ])

    copy = DataInvariants::Target.create!(name: "Archive", adapter: "syrus").rules.create!(name: rule.name)
    copy.view_grants.create!(user_id: user.id, resource: "rules")
    expect(search(query).map { |hit| [ hit[:url], hit[:breadcrumbs].last ] }).to contain_exactly(
      [ canonical_url, "Reports" ], [ "/data_invariants/rules/#{copy.id}", "Archive" ]
    )
  end

  it "finds names and numeric identifiers in All with localized parent context" do
    I18n.with_locale(:de) do
      expect(search("##{rule.id}", limit: 1)).to contain_exactly(include(
        id: target_id, title: rule.name, category: "all", matchKind: "exact",
        breadcrumbs: [ "Dateninvarianten", "Regeln", "Reports" ], url: canonical_url
      ))
    end
    expect(search(rule.id.to_s).pluck(:id)).to eq([ target_id ])
    expect(search(query, category: "jobs")).to be_empty
    expect(search("%")).to be_empty
    expect(search(" ")).to be_empty
    get canonical_url
    expect(response).to have_http_status(:ok)
  end

  it "ranks a same-named rule ahead of pack members and never resolves a pack as a rule" do
    standalone = target.rules.create!(name: "billing")
    standalone.view_grants.create!(user_id: user.id, resource: "rules")
    key = "entity:data_invariants.rule:#{standalone.id}"
    expect(search("billing", limit: 1).pluck(:id)).to eq([ key ])
    expect(search("billing").pluck(:id)).to eq([ key, target_id ])
    expect(resolve(target_id, "entity:data_invariants.pack:#{rule.id}", key, "#{key}junk").pluck(:id))
      .to eq([ target_id, key ])
  end

  it "checks rule grants on both paths and invalidates scope even with other grants remaining" do
    other = target.rules.create!(name: "Other")
    other.view_grants.create!(user_id: user.id, resource: "rules")
    rule.view_grants.create!(user_id: user.id, resource: "checks")
    scope = catalog.as_json[:scope]
    grant.destroy!
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(search(query)).to be_empty
    expect(resolve(target_id)).to be_empty
    expect(Navigation::Dispatch.new(Navigation::Catalog.new(admin), {}).resolve([ target_id ])[:targets])
      .to contain_exactly(include(id: target_id))
  end

  it "refreshes saved labels and drops removed rules" do
    key = target_id
    rule.update!(name: "Renamed")
    expect(resolve(key)).to contain_exactly(include(title: "Renamed", url: canonical_url))
    rule.destroy!
    expect(resolve(key)).to be_empty
  end

  it "withdraws discovery and saved identities when disabled or unloaded" do
    expect(resolve(target_id)).to be_present
    plugin.update!(enabled: false)
    expect(search(query)).to be_empty
    expect(resolve(target_id)).to be_empty
    plugin.update!(enabled: true)
    expect(resolve(target_id)).to be_present
    Syrus::PluginRegistry.reset!
    expect(search(query)).to be_empty
    expect(resolve(target_id)).to be_empty
  end
end
