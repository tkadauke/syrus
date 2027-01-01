require "rails_helper"

RSpec.describe "Incident smart folders", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user:) }
  let(:plugin) { PluginRecord.find_by!(name: "incidents") }
  let(:path) { "/api/v1/app/incidents" }
  let(:repository_path) { "/api/v1/app/repositories/#{repo.id}/incidents" }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin.update!(enabled: true)
    sign_in_as(user)
  end

  def record(level, repository = repo)
    Incidents::Incident.create!(title: "Queue delays", level:, objective: "Restore service", impact: "Timeouts",
      incident_repositories: [ Incidents::IncidentRepository.new(repository:) ])
  end

  let!(:critical) { record("L2") }
  let!(:minor) { record("L3") }
  let(:smart_folder_contract_subject) { "incident" }
  let(:smart_folder_contract_folder) do
    SmartFolder.ensure_builtins_for_subject!("incident")
    SmartFolder.builtins("incident").find_by!(name: "Critical")
  end
  let(:smart_folder_contract_seed_filter) { Filters::SmartFolderResolution.preset_tree("incidents_critical") }
  let(:smart_folder_contract_seed_ids) { [ critical.display_id ] }
  let(:smart_folder_contract_replacement_filter) { { "and" => [ { "field" => "level", "op" => "is", "value" => "L3" } ] } }
  let(:smart_folder_contract_replacement_ids) { [ minor.display_id ] }
  let(:smart_folder_contract_unfiltered_ids) { [ critical.display_id, minor.display_id ] }
  let(:smart_folder_contract_body) { response.parsed_body }
  let(:smart_folder_contract_result_ids) { response.parsed_body.fetch("incidents").pluck("display_id") }

  context "on the global list" do
    let(:smart_folder_contract_request) { ->(params) { get path, params: } }
    include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :index
  end

  context "on the repository tab" do
    let(:smart_folder_contract_request) { ->(params) { get repository_path, params: } }
    include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :repository
  end

  def transition(incident, action)
    request = Incidents::DecisionRequest.create!(incident:, action:, revision: "initial", proposal: {},
      rationale: "Recovered", evidence: "Probe", idempotency_key: SecureRandom.uuid)
    Incidents::DecisionEvent.create!(decision_request: request, terminal: true, outcome: "accepted",
      actor_kind: "human", user_id: user.id, result_incident_id: incident.id)
  end

  def folders
    response.parsed_body.fetch("smart_folders").index_by { |row| row.fetch("name") }
  end

  it "opens All by default and counts exactly the visible members of each preset" do
    urgent = record("L1")
    scheduled = record("L4")
    resolved = record("L1")
    completed = record("L4")
    transition(resolved, "resolve")
    transition(completed, "complete")
    record("L1", Factories.repository)
    Incidents::Responder.create!(incident: minor, user_id: user.id)
    Incidents::FollowUp.create!(incident: resolved, author: { user_id: user.id })
    post "#{path}/#{minor.id}/work", as: :json, params: {
      target_type: "incident", target_ref: resolved.id.to_s, relationship: "recurred_from"
    }
    expect(response).to be_successful
    get path
    expect(folders.fetch("All incidents")).to include("active" => true)
    choices = folders
    {
      "All incidents" => [ critical, minor, urgent, scheduled, resolved, completed ],
      "Active" => [ critical, minor, urgent ], "Critical" => [ critical, urgent ],
      "My incidents" => [ minor ], "Scheduled" => [ scheduled ], "Awaiting review" => [ resolved ],
      "Open follow-ups" => [ resolved ], "Recurring" => [ minor ], "Completed" => [ completed ]
    }.each do |name, members|
      row = choices.fetch(name)
      expect(row.fetch("count")).to eq(members.size), name
      get path, params: { smart_folder_id: row.fetch("id") }
      expect(folders.fetch(name)).to include("active" => true)
      expect(response.parsed_body.fetch("incidents").pluck("display_id")).to match_array(members.map(&:display_id))
    end
  end

  def save_folder(tree)
    post "/api/v1/app/smart_folders", params: { subject_type: "incident", filter: tree.to_json,
      smart_folder: { name: "Queue watch" } }, as: :json
    expect(response).to have_http_status(:created)
    response.parsed_body.fetch("smart_folder").fetch("id")
  end

  it "round trips a personal search, edits and renames it, and protects presets" do
    tree = { "and" => [
      { "field" => "search", "op" => "contains", "value" => "queue" },
      { "field" => "repository_id", "op" => "is", "value" => repo.id },
      *smart_folder_contract_seed_filter.fetch("and")
    ] }
    id = save_folder(tree)
    get repository_path, params: { smart_folder_id: id }
    expect(response.parsed_body.fetch("filter")).to eq(tree)
    expect(folders.fetch("Queue watch")).to include("count" => 1, "active" => true,
      "path" => "/repositories/#{repo.id}/plugin/incidents?smart_folder_id=#{id}")
    expect(smart_folder_contract_result_ids).to eq([ critical.display_id ])
    endpoint = "/api/v1/app/smart_folders/#{id}"
    patch endpoint, params: { smart_folder: { name: "Low impact" }, filter: smart_folder_contract_replacement_filter.to_json }, as: :json
    expect(response).to be_successful
    get path, params: { smart_folder_id: id }
    expect(folders.fetch("Low impact")).to include("active" => true, "count" => 1)
    expect(response.parsed_body.fetch("incidents").pluck("display_id")).to eq([ minor.display_id ])
    delete endpoint, as: :json
    expect(response).to be_successful
    delete "/api/v1/app/smart_folders/#{smart_folder_contract_folder.id}", as: :json
    expect(response).to have_http_status(:not_found)
    get path
    expect(folders).not_to have_key("Low impact")
    expect(folders).to have_key("Critical")
  end

  it "recomputes My incidents for each viewer and keeps saved folders private" do
    colleague = Factories.user(admin: false)
    RepositoryMembership.create!(user: colleague, repository: repo, role: "read")
    Incidents::Responder.create!(incident: critical, user_id: user.id)
    Incidents::Responder.create!(incident: minor, user_id: colleague.id)
    id = save_folder(smart_folder_contract_seed_filter)
    get path
    mine = folders.fetch("My incidents").fetch("id")
    get path, params: { smart_folder_id: mine }
    expect(response.parsed_body.fetch("incidents").pluck("display_id")).to eq([ critical.display_id ])
    sign_in_as(colleague)
    get path, params: { smart_folder_id: id }
    expect(folders).not_to have_key("Queue watch")
    expect(response.parsed_body.fetch("active_smart_folder_id")).not_to eq(id)
    get path, params: { smart_folder_id: mine }
    expect(response.parsed_body.fetch("incidents").pluck("display_id")).to eq([ minor.display_id ])
    delete "/api/v1/app/smart_folders/#{id}", as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "limits counts and picker options to the repository and rechecks saved searches after revocation" do
    other = Factories.repository(user:)
    target = record("L1", other)
    Incidents::Responder.create!(incident: target, user_id: user.id)
    id = save_folder("and" => [ { field: "repository_id", op: "is", value: other.id } ])
    get repository_path
    fields = response.parsed_body.fetch("filter_schema").index_by { |field| field.fetch("field") }
    expect(fields.fetch("repository_id").fetch("scoped_options").pluck("label")).to eq([ repo.slug ])
    expect(fields.fetch("responder").fetch("scoped_options")).to be_empty
    expect(folders.fetch("Queue watch").fetch("count")).to eq(0)
    get path
    expect(folders.fetch("Queue watch").fetch("count")).to eq(1)
    RepositoryMembership.find_by!(user:, repository: other).destroy!
    get path, params: { smart_folder_id: id }
    expect(folders.fetch("Queue watch").fetch("count")).to eq(0)
    expect(response.parsed_body.fetch("incidents")).to be_empty
    expect(response.body).not_to include(other.slug)
    get "/api/v1/app/repositories/#{other.id}/incidents"
    expect(response).to have_http_status(:not_found)
  end

  it "labels live human and coworker assignments separately and drops both after the owner loses access" do
    owner = Factories.user(admin: false)
    grant = RepositoryMembership.create!(user: owner, repository: repo, role: "read")
    Incidents::Responder.create!(incident: minor, user_id: owner.id)
    Incidents::CoworkerResponder.create!(incident: critical, user_id: owner.id, coworker_id: 7)
    # Coworker identities are supplied by an optional mentionable provider.
    allow(Syrus::Host::MentionableResolver).to receive(:find).and_call_original
    allow(Syrus::Host::MentionableResolver).to receive(:find).with(kind: "coworker", id: 7)
      .and_return(Struct.new(:display_name).new("Mira"))
    id = save_folder("and" => [ { field: "responder", op: "is", value: "coworker-7" } ])
    options = -> { response.parsed_body.fetch("filter_schema").find { |chip| chip["field"] == "responder" }.fetch("scoped_options") }
    get path, params: { smart_folder_id: id }
    expect(options.call).to contain_exactly({ "value" => "user-#{owner.id}", "label" => owner.display_name },
      { "value" => "coworker-7", "label" => "Coworker · Mira" })
    expect(response.parsed_body.fetch("incidents").pluck("display_id")).to eq([ critical.display_id ])
    grant.destroy!
    get path, params: { smart_folder_id: id }
    expect(options.call).to be_empty
    expect(response.parsed_body.fetch("incidents")).to be_empty
    expect(folders.fetch("Queue watch").fetch("count")).to eq(0)
  end

  it "publishes one counted All link in the desktop sidebar and withdraws the subject when disabled" do
    expect(Incidents::SidebarPages.sidebar_pages.first).to include(smart_folder_api_path: path,
      smart_folder_subject: "incident", smart_folder_all_link: false)
    id = save_folder(smart_folder_contract_replacement_filter)
    plugin.update!(enabled: false)
    get path, params: { smart_folder_id: id }
    expect(response).to have_http_status(:not_found)
    expect(SmartFolder.subject_types).not_to include("incident")
    delete "/api/v1/app/smart_folders/#{id}", as: :json
    expect(response).to have_http_status(:not_found)
    post "/api/v1/app/smart_folders", params: { subject_type: "incident", filter: smart_folder_contract_replacement_filter.to_json,
      smart_folder: { name: "Disabled" } }, as: :json
    expect(response).to have_http_status(:not_found)
    plugin.update!(enabled: true)
    get path, params: { smart_folder_id: id }
    expect(folders.fetch("Queue watch")).to include("active" => true)
  end
end
