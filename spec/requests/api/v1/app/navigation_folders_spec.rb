require "rails_helper"

RSpec.describe "Smart folders in the navigation API", type: :request do
  let!(:admin) { Factories.user(global_role: "admin") }
  let(:member) { Factories.user(global_role: "user") }

  def save_folder(subject, name)
    member.smart_folders.create!(subject_type: subject, kind: "user_defined", name:, filter: { "and" => [] })
  end

  def destinations(action, **params)
    post "/api/v1/app/navigation/#{action}", params: {
      scope: @scope, page: "/notifications", category: "navigation", limit: 1, **params
    }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("targets")
  end

  before do
    # Isolate search ordering from cold plugin autoload time on shared workers.
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Catalog::METADATA_BUDGET", 5.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
    sign_in_as(member)
    get api_v1_app_bootstrap_path
    @scope = response.parsed_body.fetch("go_to").fetch("scope")
  end

  it "learns the resolved folder and its dashboard parent and drops deleted rows" do
    folder = save_folder("job", "Blocked")
    destinations(:visit, navigation_route: "/dashboard/jobs", foreground: true)
    destinations(:visit, navigation_route: "/dashboard/jobs?smart_folder_id=#{folder.id}", foreground: true)
    id = "folder:job:global:personal:#{folder.id}"
    parent = Navigation::CorePages.by_key.fetch("dashboard.jobs").id
    expect(member.navigation_usages.find_by!(target_id: id).parent_id).to eq(parent)
    folder.update!(name: "Waiting")
    destinations(:favorites)
    expect(response.parsed_body.fetch("recents").pluck("id", "title")).to eq([ [ id, "Waiting" ], [ parent, "Jobs" ] ])
    folder.destroy!
    destinations(:favorites)
    expect(response.parsed_body.fetch("usage").keys).to eq([ parent ])
  end

  it "keeps a qualified folder ahead of partial titles and resolves its current record across edits" do
    save_folder("job", "Docs blocked backlog")
    folder = save_folder("design_doc", "Blocked")
    id = "folder:design_doc:global:personal:#{folder.id}"

    expect(destinations(:search, provider: "core.folders", query: "docs blocked")).to contain_exactly(
      include("id" => id, "title" => "Blocked", "breadcrumbs" => [ "Design Docs" ],
        "category" => "navigation", "url" => "/design_docs?smart_folder_id=#{folder.id}")
    )
    folder.update!(name: "Waiting")
    expect(destinations(:resolve, ids: [ id ])).to contain_exactly(include("id" => id, "title" => "Waiting"))
    folder.destroy!
    expect(destinations(:resolve, ids: [ id ])).to be_empty
  end
end
