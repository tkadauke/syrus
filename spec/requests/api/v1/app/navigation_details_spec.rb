require "rails_helper"
require_relative "../../../../support/shared_examples/navigation_provider"

RSpec.describe "Document and Run navigation", type: :request do
  include_context "navigation metadata for functional requests"

  let(:user) { Factories.user(global_role: "user") }
  let!(:repository) { Factories.repository }
  let!(:membership) { RepositoryMembership.create!(user:, repository:, role: "read") }
  let(:job) { Factories.job_with_run(repository:, issue_title: "Ship widgets") }
  let(:execution) { job.runs.first }
  let!(:document) { upload(repository) }
  let(:document_key) { "entity:repository_document:#{document.id}" }
  let(:run_key) { "entity:run:#{execution.id}" }
  let(:owner_id) { provider_id }

  def upload(parent, title: "Release notes")
    parent.repository_documents.create!(title:, kind: "file",
      file: { io: StringIO.new("private body"), filename: "plan_10.md", content_type: "text/markdown" })
  end

  before do
    sign_in_as(user)
    # Retain boot registrations but remove every optional plugin, including Search.
    snapshot = Syrus::PluginRegistry.snapshot
    Syrus::PluginRegistry.restore(snapshot.with(plugins: []))
  end

  def dispatch(**params)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), params)
  end

  context "repository documents" do
    let(:provider_id) { "core.repository_documents" }
    let(:query) { "PLAN_10.md" }
    let(:target_id) { document_key }
    let(:canonical_url) { "/repositories/#{repository.id}/documents/#{document.id}" }

    include_examples "a navigation provider"

    it "matches literal names, ranks exact titles before prefixes and never searches bodies" do
      extra = upload(repository, title: "Release notes 10% extra")
      upload(Factories.repository)
      expect(dispatch(limit: 1).search(provider_id, "release notes")[:targets])
        .to contain_exactly(include(id: target_id, matchKind: "exact", category: "all"))
      expect(dispatch.search(provider_id, "plan_")[:targets])
        .to contain_exactly(include(id: document_key, matchKind: "prefix"),
          include(id: "entity:repository_document:#{extra.id}", matchKind: "prefix"))
      expect(dispatch.search(provider_id, "%")[:targets])
        .to contain_exactly(include(id: "entity:repository_document:#{extra.id}", matchKind: "fuzzy"))
      expect(dispatch.search(provider_id, "private body")[:targets]).to be_empty
      expect(dispatch(category: "jobs").search(provider_id, query)[:targets]).to be_empty
    end

    it "opens the exact document independently of pagination and rejects another parent" do
      hit = dispatch.search(provider_id, query)[:targets].fetch(0)
      get hit.fetch(:url)
      expect(response).to have_http_status(:ok)
      get "/api/v1/app#{hit.fetch(:url)}"
      expect(response.parsed_body.fetch("document")).to include("id" => document.id, "filename" => "plan_10.md")
      other = Factories.repository(user:)
      get "/api/v1/app/repositories/#{other.id}/documents/#{document.id}"
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("error")).to eq("code" => "not_found", "message" => I18n.t("api.repository_documents.unavailable"))
      document.destroy!
      expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    end
  end

  context "Runs" do
    let(:provider_id) { "core.runs" }
    let(:query) { "run #{execution.id}" }
    let(:target_id) { run_key }
    let(:canonical_url) { "/jobs/#{job.id}/runs/#{execution.id}" }

    include_examples "a navigation provider"

    it "requires an explicit ID and opens only the matching Job and Workflow without transcript access" do
      expect(dispatch.search(provider_id, execution.id.to_s)[:targets]).to be_empty
      hit = dispatch(category: "jobs").search(provider_id, execution.slug)[:targets].fetch(0)
      expect(hit).to include(matchKind: "exact", breadcrumbs: [ job.slug, execution.workflow.slug ])
      get hit.fetch(:url)
      expect(response).to have_http_status(:ok)
      get "/api/v1/app#{hit.fetch(:url)}"
      expect(response.parsed_body.except("v")).to eq("id" => execution.id, "state" => execution.state,
        "workflow_id" => execution.workflow_id, "job_id" => job.id, "job_title" => job.title)
      other = Factories.job_with_run(repository:, issue_number: 43)
      get "/api/v1/app/jobs/#{other.id}/runs/#{execution.id}"
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("error")).to eq("code" => "not_found", "message" => I18n.t("api.jobs.errors.run_not_found"))
      get "/api/v1/app/admin/runs/#{execution.id}/transcript"
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "rechecks origin policy when a plugin restricts a previously visible Job" do
    job.update!(origin: "private_tasks", origin_id: "12")
    expect(dispatch.resolve([ run_key ])[:targets]).to contain_exactly(include(id: run_key))
    with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
      expect(dispatch.search("core.runs", execution.slug)).to eq(targets: [], failed: false)
      expect(dispatch.resolve([ run_key ])).to eq(targets: [], failed: false)
      get "/api/v1/app/jobs/#{job.id}/runs/#{execution.id}"
      expect(response).to have_http_status(:not_found)
    end
  end

  it "rejects delegated navigation even for the correct repository" do
    source = Factories.job_with_run(repository:, user:, issue_number: 51, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(source.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/search", params: { scope: Navigation::Catalog.new(user).as_json[:scope],
      provider: "core.repository_documents", query: document.title, repositoryId: repository.id },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "withdraws both targets on permission loss, even with a stale catalog" do
    ids = [ run_key, document_key ]
    catalog = Navigation::Catalog.new(user)
    routes = Navigation::Dispatch.new(catalog, {}).resolve(ids)[:targets].pluck(:url)
    expect(routes).to contain_exactly("/jobs/#{job.id}/runs/#{execution.id}", "/repositories/#{repository.id}/documents/#{document.id}")
    membership.destroy!
    expect(Navigation::Dispatch.new(catalog, {}).resolve(ids)).to eq(targets: [], failed: false)
    post "/api/v1/app/navigation/resolve", params: { ids:, scope: catalog.as_json[:scope] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(dispatch.resolve(ids)[:targets]).to be_empty
    routes.each do |url|
      get "/api/v1/app#{url}"
      expect(response).to have_http_status(:not_found)
    end
  end

  it "keeps mixed batches bounded and skips stale and noncanonical identities" do
    ids = [ run_key, document_key ]
    extra = 3.times.flat_map do |i|
      [ "entity:repository_document:#{upload(repository).id}",
        "entity:run:#{Factories.job_with_run(repository:, issue_number: 50 + i).runs.first.id}" ]
    end
    expect(dispatch(limit: 2).resolve(ids + extra)[:targets].pluck(:id)).to eq(ids)
    expect(dispatch.resolve([ "entity:run:0#{execution.id}", "entity:run:9999999999999999999",
      "entity:repository_document:#{document.id}x" ])).to eq(targets: [], failed: false)

    count = lambda do |keys|
      service = dispatch
      queries = []
      record = ->(event) { queries << event.payload[:sql] if event.payload[:sql].match?(/\ASELECT/i) }
      ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
        expect(service.resolve(keys)[:targets].pluck(:id)).to eq(keys)
      end
      queries.size
    end
    small = count.call(ids)
    expect(count.call(ids + extra)).to be <= small
  end
end
