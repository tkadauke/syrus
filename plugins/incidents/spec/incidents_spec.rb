require "rails_helper"

RSpec.describe "Incidents", type: :request do
  let(:user) { Factories.user(admin: false) }
  let(:a) { Factories.repository(user: user) }
  let_it_be(:b) { Factories.repository }
  let(:token) { user.generate_api_token! }
  let_it_be(:plugin) { PluginRecord.find_by!(name: "incidents") }
  let(:shared) { file_incident(a, b) }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin.update!(enabled: true)
  end

  def file_incident(*repositories, **attrs)
    links = repositories.map { |repo| Incidents::IncidentRepository.new(repository: repo) }
    Incidents::Incident.create!(title: "Queue delayed", level: "L2", impact: "Slow builds",
      incident_repositories: links, **attrs)
  end

  def read(path, bearer = token)
    get "/api/v1/app/#{path}", headers: { "Authorization" => "Bearer #{bearer}" }
    response.parsed_body
  end

  it "loads the plugin tables and unique constraints from the shared schema" do
    connection = Incidents::Incident.connection
    expect(connection.index_exists?(:incident_repositories, %i[incident_id repository_id], unique: true)).to be(true)
    expect(connection.index_exists?(:incident_slugs, :slug, unique: true)).to be(true)
  end

  it "reserves aliases against later filings and rejects collisions on rename" do
    original = shared.display_id
    shared.update!(level: "L1", title: "New title")
    expect(shared.slug).to eq("queue-delayed")
    shared.update!(slug: "slow-builds")
    another = file_incident(a)
    expect(another.reload.slug).to eq("queue-delayed-2")
    expect { another.update!(slug: "queue-delayed") }.to raise_error(ActiveRecord::RecordInvalid)
    expect(another.reload.slug).to eq("queue-delayed-2")
    expect { shared.update!(id: 123) }.to raise_error(ActiveRecord::ReadonlyAttributeError)
    [ original, "queue-delayed", "slow-builds", "#{original}-queue-delayed", "#{original}-slow-builds" ].each do |ref|
      expect(read("incidents/#{ref}").dig("incident", "display_id")).to eq(original)
    end
    read("incidents/#{original}-#{another.slug}")
    expect(response).to have_http_status(:not_found)
  end

  it "keeps collision suffixes out of the canonical reference namespace" do
    unrelated = file_incident(a, id: 2)
    first = file_incident(a, title: "INC")
    second = file_incident(a, title: "INC")
    [ unrelated, first, second ].each do |record|
      expect(read("incidents/#{record.reload.slug}").dig("incident", "id")).to eq(record.id)
      record.update!(title: "Updated title")
    end
    expect(read("incidents/INC-2").dig("incident", "id")).to eq(unrelated.id)
  end

  it "normalizes underscores in technical titles" do
    record = file_incident(a, title: "queue_worker stalled")
    expect(record.slug).to eq("queue-worker-stalled")
    expect(read("incidents/#{record.slug}").dig("incident", "id")).to eq(record.id)
  end

  it "prevents bulk removal of all repository links" do
    expect { shared.incident_repositories.clear }.to raise_error(ActiveRecord::RecordNotDestroyed)
    expect { shared.incident_repositories.delete_all }.to raise_error(ActiveRecord::RecordNotDestroyed)
    expect(shared.reload.incident_repositories.pluck(:repository_id)).to contain_exactly(a.id, b.id)
    expect(shared.destroy!).to be_destroyed
  end

  it "requires a repository and impact or a planned objective, preserving the type" do
    expect { file_incident }.to raise_error(ActiveRecord::RecordInvalid)
    expect { file_incident(a, impact: nil) }.to raise_error(ActiveRecord::RecordInvalid)
    expect { file_incident(a, level: "L5") }.to raise_error(ActiveRecord::RecordInvalid)
    expect { file_incident(a, level: "L4") }.to raise_error(ActiveRecord::RecordInvalid)
    planned = file_incident(a, level: "L4", impact: nil, objective: "Rehearse rollback")
    expect(planned).to be_planned
    expect(planned.update(level: "L3", impact: "Outage")).to be(false)
    expect(shared.update(level: "L4", objective: "Drill")).to be(false)
  end

  it "limits repository lists and metadata to current grants and revokes every lookup" do
    other = file_incident(b, title: "Hidden")
    expect(read("incidents/#{shared.display_id}").dig("incident", "repositories")).to eq([ { "id" => a.id, "slug" => a.slug } ])
    expect(read("incidents").fetch("incidents").pluck("id")).to eq([ shared.id ])
    expect(read("repositories/#{a.id}/incidents").fetch("incidents").pluck("id")).to eq([ shared.id ])
    read("repositories/#{b.id}/incidents")
    expect(response).to have_http_status(:not_found)
    read("incidents/#{other.slug}")
    expect(response).to have_http_status(:not_found)
    expect(read("incidents/#{shared.id}", b.user.generate_api_token!).dig("incident", "id")).to eq(shared.id)
    expect(read("slug_refs/#{shared.display_id}").fetch("slug_ref")).to include(
      "accessible" => true, "web_path" => shared.web_path, "api_preview_path" => "/api/v1/app/incidents/#{shared.display_id}/preview"
    )
    a.repository_memberships.where(user: user).delete_all
    expect(read("incidents").fetch("incidents")).to be_empty
    [ shared.slug, "#{shared.id}/preview" ].each do |ref|
      read("incidents/#{ref}")
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include(shared.title)
    end
    expect(read("slug_refs/#{shared.display_id}").dig("slug_ref", "accessible")).to be(false)
  end

  it "intersects delegation with grants on the same link for lists, previews and slug resolution" do
    RepositoryMembership.create!(repository: b, user: user, role: "read")
    job = Factories.job_with_run(user: user, repository: a, run_attrs: { state: "running" })
    bearer = McpInvocationContext.issue_for_app_run(job.runs.first)
    other = file_incident(b, title: "Elsewhere")
    expect(read("incidents/#{shared.display_id}", bearer).dig("incident", "repositories").pluck("id")).to eq([ a.id ])
    expect(read("incidents", bearer).fetch("incidents").pluck("id")).to eq([ shared.id ])
    expect(read("incidents/#{shared.id}/preview", bearer).fetch("incident")).not_to have_key("impact")
    expect(read("slug_refs/#{other.display_id}", bearer).dig("slug_ref", "accessible")).to be(false)
    read("incidents/#{other.id}/preview", bearer)
    expect(response).to have_http_status(:not_found)
    a.repository_memberships.where(user: user).delete_all
    expect(Incidents::Policy.new(user, delegated_repository_ids: [ a.id ]).scope).to be_empty
    expect(Incidents::Policy.new(user, delegated_repository_ids: []).scope).to be_empty
  end

  it "revokes a removed repository immediately and refuses to detach the final link" do
    shared.incident_repositories.find_by!(repository_id: a.id).destroy!
    expect(read("incidents").fetch("incidents")).to be_empty
    expect(shared.reload.incident_repositories.sole.destroy).to be(false)
    expect(Incidents::Policy.new(b.user).find!(shared.slug)).to eq(shared)
  end

  it "keeps archived links and rolls back all detachments if retirement would orphan any incident" do
    shared
    single = file_incident(a)
    a.archive!
    expect(a.destroy).to be(false)
    expect(shared.reload.incident_repositories.count).to eq(2)
    expect(read("incidents").fetch("incidents").pluck("id")).to eq([ single.id, shared.id ])
  end

  it "blocks deletion when incident links cannot be checked" do
    shared
    allow(Incidents::IncidentRepository).to receive(:where).and_raise(ActiveRecord::StatementInvalid)
    expect(a.destroy).to be(false)
    expect(a.errors.full_messages).to include(I18n.t("incidents.retirement_failed"))
    expect(a.reload).to be_persisted
  end

  it "hides disabled contributions, preserves data and prevents orphaning during retirement" do
    operations = Incidents::PermissionProvider.permission_capability_descriptors.map(&:operation)
    expect(operations).to match_array(%w[
      read_incident_review draft_incident_review request_incident_review_sign_off
      list_outstanding_incident_work propose_incident_follow_up set_incident_disposition list_incident_links link_incident_resource unlink_incident_resource
      connect_incident_chat preview_incident_chat list_incident_media read_incident_media attach_incident_media search_incidents find_related_incidents list_incidents read_incident read_incident_timeline write_incident_timeline
      update_incident request_incident_decision manage_incident_participants
      propose_incident revise_incident_proposal withdraw_incident_proposal incident_proposal_status
    ].map { |name| "incidents.records/#{name}@v1" })
    expect(Incidents::RepoPageTabs.repo_page_tabs(repository: b, user: user)).to be_empty
    expect(Incidents::SidebarPages.sidebar_pages.first[:paths]).to include("/incidents/:id")
    shared
    plugin.update!(enabled: false)
    read("incidents")
    expect(response).to have_http_status(:not_found)
    read("slug_refs/#{shared.display_id}")
    expect(response).to have_http_status(:not_found)
    b.destroy!
    expect(shared.reload.incident_repositories.pluck(:repository_id)).to eq([ a.id ])
    expect(a.destroy).to be(false)
    expect(a.reload).to be_persisted
    plugin.update!(enabled: true)
    expect(read("incidents/#{shared.id}").dig("incident", "title")).to eq(shared.title)
  end
end
