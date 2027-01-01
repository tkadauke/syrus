require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Team Directory navigation", type: :request do
  let(:user) { Factories.user(global_role: "user", locale: "la") }
  let!(:person) do
    Factories.user(first_name: "Ada", last_name: "Lovelace", github_handle: "@analyst",
      email_address: "private@example.com", global_role: "admin")
  end
  let(:provider_id) { "team_directory.profiles" }
  let(:owner_id) { provider_id }
  let(:query) { "ada lovelace" }
  let(:target_id) { "entity:team_directory.profile:#{person.id}" }
  let(:canonical_url) { "/profiles/#{person.id}" }

  before { sign_in_as(user) }

  include_context "navigation provider requests"

  def targets(action, **params)
    post "/api/v1/app/navigation/#{action}", params: { scope: navigation_manifest.fetch("scope"), **params }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("targets")
  end

  def search(text, **params)
    targets(:search, provider: provider_id, query: text, **params)
  end

  it_behaves_like "a saved navigation destination", "team_directory"
  include_examples "a navigation provider"

  it "lets ordinary viewers find a public profile in All without management details" do
    expect(search("@ANALYST")).to contain_exactly(
      include("id" => target_id, "title" => "Ada Lovelace", "subtitle" => "@analyst",
        "category" => "all", "breadcrumbs" => [ "Collegium" ], "url" => canonical_url)
    )
    expect(response.body).not_to match(/private|admin|global_role|email/i)
    expect(search("private")).to be_empty
    expect(search("Lovelace", category: "jobs")).to be_empty
  end

  it "uses a handle alone as a label and restricts @ queries to handles" do
    person.update!(first_name: nil, last_name: nil)
    Factories.user(name: "Analyst")
    expect(search("@analyst")).to contain_exactly(include("id" => target_id, "title" => "@analyst"))
  end

  it "bounds literal matches and refreshes multiple identities after a rename" do
    other = Factories.user(name: "Ada Byron")
    other_id = "entity:team_directory.profile:#{other.id}"
    expect(search("Ada", limit: 1).size).to eq(1)
    expect(search("A%")).to be_empty
    person.update!(last_name: "King")
    expect(targets(:resolve, ids: [ other_id, target_id, "#{target_id}x", "entity:admin.user:#{person.id}" ]))
      .to match([ include("title" => "Ada Byron"), include("title" => "Ada King") ])
  end

  it "withdraws identities without public labels and never searches email-derived names" do
    expect(search("analyst").pluck("id")).to include(target_id)
    person.update!(first_name: nil, last_name: nil, github_handle: nil, name: person.email_address)
    expect(search("private")).to be_empty
    expect(targets(:resolve, ids: [ target_id ])).to be_empty
    person.update!(name: nil)
    expect(targets(:resolve, ids: [ target_id ])).to be_empty
  end

  context "with only one operator" do
    let(:person) { nil }

    it "hides the directory even for an otherwise addressable profile" do
      user.update!(name: "Solo")
      expect(navigation_manifest.fetch("providers").pluck("id")).not_to include(provider_id)
      expect(search("Solo")).to be_empty
      expect(targets(:resolve, ids: [ "entity:team_directory.profile:#{user.id}" ])).to be_empty
    end
  end

  it "rejects saved identities submitted under another viewer's scope" do
    scope = navigation_manifest.fetch("scope")
    sign_in_as(person)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "drops discovery and saved profiles when disabled or unloaded" do
    plugin = PluginRecord.find_by!(name: "team_directory")
    expect(search("Ada").pluck("id")).to include(target_id)
    scope = navigation_manifest.fetch("scope")
    plugin.update!(enabled: false)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(search("Ada")).to be_empty
    expect(targets(:resolve, ids: [ target_id ])).to be_empty
    plugin.update!(enabled: true)
    expect(navigation_manifest.fetch("providers").pluck("id")).to include(provider_id)
    Syrus::PluginRegistry.reset!
    expect(search("Ada")).to be_empty
    expect(targets(:resolve, ids: [ target_id ])).to be_empty
  end

  it "rejects an invocation token even with a signed-in viewer's scope" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/search", params: { scope: navigation_manifest.fetch("scope"), provider: provider_id, query: },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end
end
