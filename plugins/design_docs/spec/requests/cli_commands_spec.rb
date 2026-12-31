require "rails_helper"

RSpec.describe "Design Docs CLI commands", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    DesignDocs.register! unless PluginRecord.exists?(name: "design_docs")
    PluginRecord.find_by!(name: "design_docs").update!(enabled: true)
    sign_in_as(user)
  end

  it "lists visible design docs in the former table shape and supports repository scoping" do
    DesignDocs::Create.call(user: user, attributes: { title: "Included", markdown: "Body", repository_ids: [ repository.id ] })
    DesignDocs::Create.call(user: user, attributes: { title: "Excluded", markdown: "Body" })

    post "/api/v1/app/cli_commands/execute", params: {
      plugin: "design_docs", path: %w[docs list], args: [], flags: { repo: repository.slug }
    }, as: :json

    expect(response).to have_http_status(:ok)
    result = response.parsed_body.fetch("result")
    expect(result.fetch("columns")).to eq(%w[DOC TITLE STATE VISIBILITY OWNER REPOS UPDATED])
    expect(result.fetch("rows").map { |row| row.fetch(1) }).to eq([ "Included" ])
  end

  it "shows a design doc by its prefixed identifier with the rendered body shape" do
    design_doc = DesignDocs::Create.call(user: user, attributes: { title: "Command API", markdown: "# Body" }).design_doc

    post "/api/v1/app/cli_commands/execute", params: {
      plugin: "design_docs", path: %w[docs show], args: [ design_doc.display_id ], flags: {}
    }, as: :json

    expect(response).to have_http_status(:ok)
    text = response.parsed_body.dig("result", "text")
    expect(text).to include("#{design_doc.display_id} · Command API", "State: draft", "# Body")
  end
end
