require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Terminal navigation", type: :request do
  let(:user) { Factories.user }
  let(:other) { Factories.user }
  let(:provider_id) { "terminal.sessions" }
  let(:owner_id) { provider_id }
  let(:query) { "deploy" }
  let!(:shell) { create_shell(user, "Deploy shell") }
  let(:target_id) { "entity:terminal.session:#{shell.id}" }
  let(:canonical_url) { "/terminal/sessions/#{shell.id}" }
  let(:plugin) { PluginRecord.find_or_create_by!(name: "terminal") }

  # The catalog bounds each provider's metadata call to ~100 ms. A cold first
  # build can exceed that, recording a "-" version the next request disagrees
  # with. These examples are not about that budget, so give it ample room.
  before do
    stub_const("Navigation::Catalog::METADATA_BUDGET", 10.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
  end

  before do
    plugin.update!(enabled: true, disableable: true)
    sign_in_as(user)
  end

  def create_shell(owner, name)
    Terminal::Session.create!(user: owner, name:, working_directory: "/private/path", started_at: Time.current)
  end

  def catalog = Navigation::Catalog.new(user)

  def targets(action, **params)
    post "/api/v1/app/navigation/#{action}", params: { scope: catalog.as_json[:scope], **params }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("targets")
  end

  def search(text, **params) = targets(:search, provider: provider_id, query: text, **params)

  include_examples "a navigation provider"

  it "only discovers own running labels and explicit IDs, even for an admin" do
    user.update!(global_role: "admin")
    foreign = create_shell(other, "Deploy private")
    create_shell(user, "Deploy closed").update!(finished_at: Time.current, outcome: "exited")
    expect(search(query, user_id: other.id)).to contain_exactly(include(
      "id" => target_id, "category" => "all", "title" => shell.name, "breadcrumbs" => [ "Terminal" ]
    ))
    expect(search("##{shell.id}").pluck("url")).to eq([ canonical_url ])
    expect(search(foreign.id.to_s)).to be_empty
    expect(search("private")).to be_empty
    expect(search("%")).to be_empty
    expect(search(query, category: "jobs")).to be_empty
    result = search(query).to_json
    expect(result).not_to include(shell.auth_token)
    expect(result).not_to include(shell.working_directory)
  end

  it "serves a bookmarked route and localizes its parent and session ID" do
    user.update!(locale: "la")
    expect(targets(:resolve, ids: [ target_id ])).to contain_exactly(include(
      "breadcrumbs" => [ "Terminale" ], "subtitle" => "Sessio ##{shell.id}"
    ))
    get canonical_url
    expect(response).to have_http_status(:ok)
  end

  it "rejects delegated invocation tokens even for the session owner" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/resolve", params: { scope: catalog.as_json[:scope], ids: [ target_id ] },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "bounds discovery and rechecks each saved identity on access loss or closure" do
    second = create_shell(user, "Deploy again")
    second_id = "entity:terminal.session:#{second.id}"
    expect(search(query, limit: 1).size).to eq(1)
    ids = [ target_id, second_id, "#{target_id}x" ]
    expect(targets(:resolve, ids:).pluck("id")).to eq([ target_id, second_id ])
    shell.update!(user: other)
    expect(targets(:resolve, ids:).pluck("id")).to eq([ second_id ])
    second.update!(finished_at: Time.current, outcome: "killed")
    expect(targets(:resolve, ids:)).to be_empty
  end

  it "withdraws discovery and saved targets when disabled or unloaded" do
    expect(search(query)).not_to be_empty
    plugin.update!(enabled: false)
    expect(search(query)).to be_empty
    expect(targets(:resolve, ids: [ target_id ])).to be_empty
    plugin.update!(enabled: true)
    Syrus::PluginRegistry.reset!
    expect(catalog.as_json[:providers].pluck(:id)).not_to include(provider_id)
    expect(Navigation::Dispatch.new(catalog, {}).resolve([ target_id ])[:targets]).to be_empty
  end
end
