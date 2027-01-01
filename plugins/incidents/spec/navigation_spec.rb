require "rails_helper"
require_relative "../db/migrate/20261231051449_add_navigation_title_to_incidents"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Incident navigation", type: :request do
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user:) }
  let(:other) { Factories.repository }
  let(:incident) { file_incident(repo, other) }
  let(:provider_id) { "incidents.records" }
  let(:owner_id) { provider_id }
  let(:query) { "queue delayed" }
  let(:target_id) { "slug:INC:#{incident.id}" }
  let(:canonical_url) { "/incidents/#{incident.display_id}" }
  let(:plugin) { PluginRecord.find_by!(name: "incidents") }

  before do
    Syrus::PluginRegistry.reset!
    Incidents.register!
    plugin.update!(enabled: true)
    incident
  end

  def file_incident(*repos, title: "Queue delayed")
    Incidents::Incident.create!(title:, level: "L2", impact: "Slow builds",
      incident_repositories: repos.map { |repository| Incidents::IncidentRepository.new(repository:) })
  end

  def dispatch(**options)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), options)
  end

  def search(text = query, **options)
    dispatch(**options).search(provider_id, text).fetch(:targets)
  end

  it_behaves_like "a saved navigation destination", "incidents" do
    # The other examples isolate the incident provider. Exercise its slug
    # alongside the built-in fallback and the optional index here.
    before { Syrus::PluginRegistry.restore(Syrus::PluginRegistry.boot_snapshot) }
  end
  include_examples "a navigation provider"

  it "ranks an exact Unicode title ahead of newer partial matches regardless of case" do
    incident.update!(title: "Überlastung")
    file_incident(repo, title: "überlastung im Netzwerk")
    file_incident(repo, title: "Warnung vor Überlastung")

    [ "Überlastung", "überlastung" ].each do |term|
      expect(search(term, limit: 1)).to contain_exactly(
        include(id: target_id, title: "Überlastung", matchKind: "exact")
      )
    end
  end

  it "resolves localized current states together without making evidence searchable" do
    sign_in_as(user)
    Incidents::Responder.create!(incident:, user_id: user.id)
    path = "/api/v1/app/incidents/#{incident.display_id}"
    get path
    revision = response.parsed_body.dig("incident", "response", "revision")
    post "#{path}/response", params: { operation: "mitigate", revision:, idempotency_key: SecureRandom.uuid,
      proposal: { intervention: "Rollback", impact: "Reduced" }, rationale: "Recovery", evidence: "Canary probe" }, as: :json
    expect(response).to be_successful
    duplicate = file_incident(repo)
    expect(search("Canary probe")).to be_empty
    I18n.with_locale(:de) do
      expect(search).to contain_exactly(
        include(id: target_id, breadcrumbs: [ "Vorfälle" ], status: "Eingedämmt"),
        include(id: "slug:INC:#{duplicate.id}", status: "Aktiv")
      )
    end
  end

  it "keeps duplicate titles distinct and converges title and reference hits on the INC resolver" do
    duplicate = file_incident(repo)
    expect(search.pluck(:id)).to contain_exactly(target_id, "slug:INC:#{duplicate.id}")
    expect(search(incident.display_id.downcase).sole).to include(id: target_id, owner: owner_id,
      url: SlugRefs::Resolver.resolve(incident.display_id, user:).to_h.fetch(:web_path), slug: incident.display_id,
      title: incident.title, category: "all", breadcrumbs: [ "Incidents" ], status: "Active", subtitle: "L2")
    expect(search(category: "navigation")).to be_empty
    incident.update!(title: incident.display_id)
    expect(search(incident.display_id).pluck(:id)).to eq([ target_id ])
  end

  it "prioritizes exact titles before applying the limit and skips redacted text" do
    file_incident(repo, title: "Queue delayed again")
    file_incident(repo, title: "Investigating queue delayed access_token=synthetic123")
    expect(search(limit: 1).sole).to include(id: target_id, matchKind: "exact")
    expect(search("synthetic123")).to be_empty
    expect(search("Investigating").sole[:title]).not_to include("synthetic123")
  end

  it "backfills searchable Unicode titles without letting legacy secrets compete for a slot" do
    incident.update!(title: "Überlastung synthetic123")
    probe = file_incident(repo, title: "Probe access_token=synthetic123")
    # Reproduce rows written before the projection existed.
    Incidents::Incident.where(id: [ incident.id, probe.id ]).update_all(navigation_title: nil)
    2.times { AddNavigationTitleToIncidents.new.migrate(:up) }

    expect(search("überlastung").pluck(:id)).to eq([ target_id ])
    expect(search("probe").pluck(:slug)).to eq([ probe.display_id ])
    expect(search("synthetic123", limit: 1).pluck(:id)).to eq([ target_id ])
  end

  it "keeps the same visible hit at the limit when only a masked value changes" do
    incident.update!(title: "Report synthetic123")
    probe = file_incident(repo, title: "Probe access_token=synthetic123")
    expect(search("synthetic123", limit: 1).pluck(:id)).to eq([ target_id ])

    probe.update!(title: "Probe access_token=other456")
    expect(search("synthetic123", limit: 1).pluck(:id)).to eq([ target_id ])
  end

  it "refreshes renamed targets in a mixed batch and drops deleted or malformed references" do
    saved = search.sole
    incident.update!(title: "Dispatch stalled", slug: "dispatch-stalled")
    expect(search).to be_empty
    ids = [ "slug:INC:0#{incident.id}", saved[:id], "slug:INC:bad", saved[:id] ]
    expect(dispatch.resolve(ids)[:targets]).to contain_exactly(include(id: target_id, title: incident.title, url: canonical_url))
    incident.destroy!
    expect(dispatch.resolve(ids)[:targets]).to be_empty
  end

  it "filters before limiting and rechecks current access even for a previously valid identity" do
    hidden = file_incident(other)
    expect(search(limit: 1).sole[:id]).to eq(target_id)
    expect(search(hidden.display_id)).to be_empty
    service = dispatch
    expect(service.resolve([ target_id, "slug:INC:#{hidden.id}" ])[:targets].pluck(:id)).to eq([ target_id ])
    repo.repository_memberships.where(user:).delete_all
    expect(service.resolve([ target_id ])[:targets]).to be_empty
    expect(search).to be_empty
  end

  it "honors narrowed invocation scope independently of the current page" do
    context = Navigation::Dispatch::Context.new(user:, repository_ids: [], repository_id: nil,
      page: "/incidents", category: "all", limit: 10, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10, report_failure: -> { })
    expect(Incidents::NavigationProvider.search(query, context)).to be_empty
    expect(Incidents::NavigationProvider.resolve([ target_id ], context)).to be_empty
  end

  it "matches literal title text without searching impact or exposing hidden repository names" do
    expect(search("Slow builds")).to be_empty
    expect(search("  ")).to be_empty
    incident.update!(title: "99%_ready")
    expect(search("%_").sole.to_json).not_to include(other.slug)
    expect(search("__")).to be_empty
  end

  it "withdraws discovery and saved links on disable and unload" do
    plugin.update!(enabled: false)
    expect(search).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    plugin.update!(enabled: true)
    expect(search.sole[:id]).to eq(target_id)
    Syrus::PluginRegistry.reset!
    expect(search).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end
end
