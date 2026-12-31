require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_ui"

RSpec.describe "A target's repository link", :monitors, type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:repository) { Factories.repository(user: admin) }
  let(:rules) { Monitors::RuleService.new(credential_lookup: found_credentials) }

  before { enable_monitors_plugin }

  def attributes(**extra) = { name: "staging-linked", base_url: "https://staging.example.com", credential_refs: [] }.merge(extra)

  it "is saved with the target through the rule service" do
    result = rules.create_target(attributes(repository_id: repository.id))

    expect(result).to be_ok
    expect(result.value.repository).to eq(repository)
    expect(Monitors::TargetView.call(result.value)).to include(repository_id: repository.id, repository: { id: repository.id, slug: repository.slug })
  end

  it "is optional, and can be removed again" do
    target = rules.create_target(attributes).value
    expect(Monitors::TargetView.call(target)).to include(repository_id: nil, repository: nil)

    rules.update_target(target, repository_id: repository.id)
    expect(rules.update_target(target.reload, repository_id: nil)).to be_ok
    expect(target.reload.repository_id).to be_nil
  end

  it "is refused with a typed reason when the repository does not exist" do
    result = rules.create_target(attributes(repository_id: 0))

    expect(result.refusals.map(&:to_h)).to contain_exactly(include(code: :record_invalid, path: [ "repository_id" ], fields: include(reason: "repository_unknown")))
    expect(result.refusals.first.message).to include(I18n.t!("monitors.record_errors.repository_unknown"))
  end

  it "is set from the Targets page endpoints, which list the repositories to choose from" do
    sign_in_as(admin)

    post "/api/v1/app/monitors/targets", params: attributes(repository_id: repository.id).to_json, headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    expect(JSON.parse(response.body).dig("target", "repository", "slug")).to eq(repository.slug)

    get "/api/v1/app/monitors/targets"
    expect(JSON.parse(response.body).fetch("repositories")).to include("id" => repository.id, "slug" => repository.slug)
  end
end
