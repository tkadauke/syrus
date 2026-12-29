require "rails_helper"

RSpec.describe DataInvariants::Engine, type: :request do
  let(:plugin) { PluginRecord.find_by!(name: "data_invariants") }
  let!(:admin) { Factories.user(admin: true) }
  let(:headers) { { "Authorization" => "Bearer #{admin.generate_api_token!}" } }
  let(:path) { "/api/v1/admin/data_invariants" }

  before { PluginRecord.find_by!(name: "credential_store").update!(enabled: true) }

  it "withdraws permissions and routes on disable while retaining all plugin data" do
    expect(plugin).not_to be_enabled
    expect(permission_providers).not_to include(DataInvariants::PermissionProvider)
    plugin.update!(enabled: true)
    expect(permission_providers).to include(DataInvariants::PermissionProvider)
    target = DataInvariants::Target.create!(name: "Local", adapter: "syrus")
    rule = target.rules.create!(name: "Owners")
    version = rule.versions.build(number: 1, sql: "SELECT 42")
    version.save!(validate: false) # Historical inventory entry from before publication checks.
    get "#{path}/targets", headers: headers
    expect(response.parsed_body.fetch("targets")).to eq([ { "id" => target.id, "name" => "Local", "adapter" => "syrus" } ])
    get "#{path}/rules", headers: headers
    expect(response.parsed_body.fetch("rules").sole).to include("name" => "Owners", "target_id" => target.id)
    expect(response.body).not_to include(version.sql)

    plugin.update!(enabled: false)
    expect(permission_providers).not_to include(DataInvariants::PermissionProvider)
    %w[rules targets].each do |resource|
      get "#{path}/#{resource}", headers: headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.dig("error", "code")).to eq("plugin_disabled")
    end
    expect(version.reload.rule.target).to eq(target)
  end

  it "requires fresh permission for observation and management and redacts definitions" do
    descriptors = DataInvariants::PermissionProvider.permission_capability_descriptors
    expect(descriptors.map(&:operation)).to contain_exactly("data_invariants/observe@v1", "data_invariants/manage@v1",
      *DataInvariants::PermissionProvider::ACTION_OPERATIONS.keys.map { |name| "data_invariants/#{name}@v1" },
      *DataInvariants::PermissionProvider::VIEW_OPERATIONS.keys.map { |name| "data_invariants/#{name}@v1" })
    descriptors.each do |descriptor|
      expect(descriptor.defaults.values.uniq).to eq([ :ask ])
      expect(descriptor.maximum_autonomy).to eq(:invocation)
      expect(descriptor.redactor.call(sql: "SELECT 42")).to eq({})
    end
  end

  it "requires administrator access" do
    plugin.update!(enabled: true)
    token = Factories.user(admin: false).generate_api_token!
    get "#{path}/rules", headers: { "Authorization" => "Bearer #{token}" }
    expect(response).to have_http_status(:forbidden)
  end

  it "limits purge ownership to the plugin tables" do
    expect(Syrus::PluginPurge.new("data_invariants").report.tables).to contain_exactly(
      "data_invariants_action_grants", "data_invariants_targets", "data_invariants_rules", "data_invariants_rule_versions", "data_invariants_checks",
      "data_invariants_violations", "data_invariants_occurrences", "data_invariants_view_grants", "data_invariants_job_links", "data_invariants_filings"
    )
  end
end
