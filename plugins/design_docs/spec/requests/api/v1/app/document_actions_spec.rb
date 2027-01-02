require "rails_helper"

RSpec.describe "Design document actions", type: :request do
  let!(:owner) { Factories.user(admin: true) }
  let(:reader) { Factories.user(admin: false) }
  let(:actor) { owner }
  let(:doc) do
    DesignDocs::Create.call(user: owner, attributes: {
      title: "Design outline", markdown: "# Checkout\nPay now\n", collaborator_user_ids: [ reader.id ]
    }).design_doc
  end
  let(:current) { { type: "design_doc", id: doc.id.to_s, revision: DesignDocs::DocumentActions.revision(doc.reload) } }

  before do
    DesignDocs.register! unless PluginRecord.exists?(name: "design_docs")
    PluginRecord.find_by!(name: "design_docs").update!(enabled: true)
    sign_in_as(actor)
  end

  def actions(command = nil, target: current, query: "")
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: {
      provider: "design_docs.documents", account: actor.id, route: "/design_docs", selection: [], current: target, command:, query:
    }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def guard
    { action_account: actor.id, action_revision: current[:revision] }
  end

  def suggest
    DesignDocs::CreateSuggestion.call(design_doc: doc, user: reader, attributes: {
      start_offset: 11, end_offset: 18, original_markdown: "Pay now", proposed_markdown: "Pay later"
    }).suggestion
  end

  it "creates private drafts for the current actor and rejects a switched account" do
    body = { design_doc: { title: "First draft", markdown: "# Goals" } }
    post "/api/v1/app/design_docs", params: body.merge(action_account: reader.id), as: :json
    expect(response).to have_http_status(:conflict)
    expect(DesignDocs::DesignDoc.where(title: "First draft")).to be_empty
    post "/api/v1/app/design_docs", params: body.merge(action_account: actor.id), as: :json
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("design_doc")).to include(
      "owner" => include("id" => actor.id), "visibility" => "private", "state" => "draft",
      "sections" => [ include("text" => "Goals", "start_offset" => 0) ]
    )
  end

  it "loads the selected revision and checkpoints an owner edit" do
    path = "/api/v1/app/design_docs/#{doc.id}"
    get path, params: guard.merge(action_doc_id: doc.id)
    expect(response).to have_http_status(:ok)
    base = response.parsed_body.dig("design_doc", "canonical_revision")
    patch path, params: guard.merge(design_doc: { markdown: "# Delivery", base_revision: base, checkpoint: true }), as: :json
    expect(response).to have_http_status(:ok)
    expect(doc.reload.current_version).to have_attributes(markdown: "# Delivery", actor_user: owner)
    expect(response.parsed_body.fetch("sections")).to include(include("text" => "Delivery"))
  end

  it "withholds editing and review on archived docs and explains missing headings" do
    doc.update!(state: "archived", markdown: "No outline")
    rows = actions
    expect(rows.pluck("key") & %w[edit comment suggest accept reject resolve]).to be_empty
    expect(rows).to include(include("key" => "copy", "disabled" => be_present), include("key" => "export", "disabled" => nil))
    expect(actions("edit", target: nil, query: doc.display_id)).to be_empty
  end

  it "offers exact heading choices and blocks comparison without a previous version" do
    expect(actions).to include(include("key" => "compare", "disabled" => be_present))
    expect(actions("copy")).to include(include("id" => "#{doc.id}:0", "revision" => current[:revision]))
    expect(actions("jobs", query: "EcKo")).to include(include("id" => "#{doc.id}:0", "label" => include("Checkout")))
    expect(actions("copy", query: "Pay now")).to be_empty
    expect(actions("jobs", query: "missing")).to be_empty
    expect(actions("edit", target: nil, query: doc.display_id)).to include(include("id" => doc.id.to_s))
  end

  it "rejects an old revision before adding a comment and retires disabled commands" do
    saved = guard
    DesignDocs::Update.call(design_doc: doc, user: owner, attributes: { markdown: "Revised", base_revision: doc.canonical_revision })
    post "/api/v1/app/design_docs/#{doc.id}/comments", params: saved.merge(comment: { body: "Hello" }), as: :json
    expect(response).to have_http_status(:conflict)
    expect(doc.threads).to be_empty
    expect(actions.pluck("key")).not_to include("edit")
    PluginRecord.find_by!(name: "design_docs").update!(enabled: false)
    get "/api/v1/app/design_docs/#{doc.id}", params: saved
    expect(response).to have_http_status(:not_found)
  end

  it "281 leaves no anchor, thread or version after a rejected comment" do
    before = doc.attributes.slice("markdown", "current_version_id")
    versions = doc.versions.ids
    post "/api/v1/app/design_docs/#{doc.id}/comments", params: guard.merge(comment: { body: "  " }), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.dig("error", "code")).to eq("validation_failed")
    expect(doc.reload.attributes).to include(before)
    expect(doc.versions.ids).to match_array(versions)
    expect(doc.anchors).to be_empty
    expect(doc.threads).to be_empty
  end

  it "282 keeps a thread open when a reply arrives after lookup" do
    thread = DesignDocs::CreateComment.call(design_doc: doc, user: reader, attributes: { body: "Why?" }).thread
    choice = actions("resolve").first
    DesignDocs::CreateComment.call(design_doc: doc, user: reader, attributes: { thread_id: thread.id, body: "One more question" })
    path = "/api/v1/app/design_docs/#{doc.id}/threads/#{thread.id}/resolve"
    post path, params: guard.merge(record_revision: choice["revision"].partition(":").last), as: :json
    expect(response).to have_http_status(:conflict)
    expect(thread.reload.state).to eq("open")
    fresh = actions("resolve").first
    post path, params: guard.merge(record_revision: fresh["revision"].partition(":").last), as: :json
    expect(response).to have_http_status(:ok)
    expect(thread.reload.state).to eq("resolved")
  end

  it "only resolves the selected open thread once" do
    thread = DesignDocs::CreateComment.call(design_doc: doc, user: reader, attributes: { body: "Why?" }).thread
    choice = actions("resolve").first
    expect(choice["id"]).to eq("#{doc.id}:#{thread.id}")
    params = guard.merge(record_revision: choice["revision"].partition(":").last)
    path = "/api/v1/app/design_docs/#{doc.id}/threads/#{thread.id}/resolve"
    post path, params:, as: :json
    expect(thread.reload.state).to eq("resolved")
    post path, params:, as: :json
    expect(response).to have_http_status(:conflict)
    expect(actions.pluck("key")).not_to include("resolve")
  end

  %w[accept reject].each do |decision|
    it "binds #{decision} to the reviewed proposal" do
      suggestion = suggest
      choice = actions(decision).first
      path = "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/#{decision}"
      post path, params: guard.merge(record_revision: "stale"), as: :json
      expect(response).to have_http_status(:conflict)
      expect(suggestion.reload.state).to eq("pending")
      post path, params: guard.merge(record_revision: choice["revision"].partition(":").last), as: :json
      expect(response).to have_http_status(:ok)
      expect(suggestion.reload.state).to eq("#{decision}ed")
      expect(suggestion.reviewed_by_user).to eq(owner)
      expect(doc.reload.markdown).to include(decision == "accept" ? "Pay later" : "Pay now")
    end
  end

  context "as a collaborator" do
    let(:actor) { reader }

    it "allows suggestions but withholds owner decisions and inaccessible documents" do
      suggest
      keys = actions.pluck("key")
      expect(keys).to include("comment", "suggest")
      expect(keys & %w[resolve accept reject]).to be_empty
      hidden = DesignDocs::Create.call(user: owner, attributes: { title: "Hidden", markdown: "Private" }).design_doc
      expect(actions("export", target: nil, query: hidden.display_id)).to be_empty
      doc.collaborators.destroy_all
      expect(actions("export", target: nil, query: doc.display_id)).to be_empty
    end
  end
end
