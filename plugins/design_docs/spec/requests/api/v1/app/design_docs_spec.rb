require "rails_helper"

RSpec.describe "API: /api/v1/app/design_docs", type: :request do
  include ActiveJob::TestHelper

  let(:owner) { Factories.user(email_address: "owner@example.com") }
  let(:collaborator) { Factories.user(email_address: "collaborator@example.com") }
  let(:outsider) { Factories.user(email_address: "outsider@example.com") }
  let(:admin) { Factories.user(email_address: "admin@example.com", admin: true) }
  let(:repository) { Factories.repository(user: owner, owner: "acme", name: "widgets") }

  before do
    DesignDocs.register! unless PluginRecord.exists?(name: "design_docs")
  end

  def parse_body
    JSON.parse(response.body)
  end

  def capture_sql
    queries = []
    callback = ->(_name, _started, _finished, _id, payload) do
      next if payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  def create_design_doc(**attrs)
    doc = DesignDoc.create!({
      owner_user: owner,
      title: "Checkout design",
      markdown: "# Checkout",
      visibility: "private"
    }.merge(attrs))
    version = doc.versions.create!(
      markdown: doc.markdown,
      version_number: 1,
      actor_kind: "user",
      actor_user: owner
    )
    doc.update!(current_version: version)
    doc
  end

  it "batch resolves only visible saved documents without a query per document" do
    docs = Array.new(5) { |n| create_design_doc(title: "Checkout #{n}") }
    hidden = create_design_doc(owner_user: outsider)
    resolve = lambda do |records|
      capture_sql do
        ids = records.map(&:id) + [ hidden.id ]
        expect(DesignDocs::SlugType.records_for(ids, user: owner)).to eq(records.index_by(&:id))
      end
    end
    single = resolve.call(docs.take(1))
    expect(resolve.call(docs).size).to be <= single.size + 1
  end

  describe "SmartFolder/FilterBar conformance" do
    let!(:contract_owned) { create_design_doc(title: "Owned") }
    let!(:contract_accepted) { create_design_doc(title: "Accepted", state: "accepted") }
    let(:smart_folder_contract_subject) { DesignDocs::SmartFolders::SUBJECT }
    let(:smart_folder_contract_folder) do
      SmartFolder.ensure_builtins_for_subject!(smart_folder_contract_subject)
      SmartFolder.builtins(smart_folder_contract_subject).find_by!(name: "My docs")
    end
    let(:smart_folder_contract_seed_filter) { Filters::SmartFolderResolution.preset_tree("design_docs_mine") }
    let(:smart_folder_contract_seed_ids) { [ contract_owned.id, contract_accepted.id ] }
    let(:smart_folder_contract_replacement_filter) { { "and" => [ { "field" => "state", "op" => "is", "value" => "accepted" } ] } }
    let(:smart_folder_contract_replacement_ids) { [ contract_accepted.id ] }
    let(:smart_folder_contract_unfiltered_ids) { [ contract_owned.id, contract_accepted.id ] }
    let(:smart_folder_contract_request) { ->(params) { get "/api/v1/app/design_docs", params: params } }
    let(:smart_folder_contract_body) { parse_body }
    let(:smart_folder_contract_result_ids) { smart_folder_contract_body.fetch("design_docs").map { |row| row.fetch("id") } }

    before { sign_in_as(owner) }

    include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :index
  end

  it "returns not found when the design_docs plugin is disabled" do
    PluginRecord.find_by!(name: "design_docs").update!(enabled: false)
    sign_in_as(owner)

    get "/api/v1/app/design_docs"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  end

  it "creates a design doc with DOC identity, initial version, repositories, collaborators, and origin chat" do
    chat = ChatSession.create!(user: owner, title: "Design chat")
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(owner)

    expect {
      post "/api/v1/app/design_docs", params: {
        design_doc: {
          title: " Design Brief ",
          markdown: "# Brief",
          visibility: "public",
          repository_ids: [ repository.id ],
          collaborator_user_ids: [ collaborator.id ],
          origin_chat_session_id: chat.id
        }
      }
    }.to change(DesignDoc, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:created)
    doc = DesignDoc.last
    body = parse_body.fetch("design_doc")
    expect(body).to include(
      "id" => doc.id,
      "display_id" => "DOC-#{doc.id}",
      "title" => "Design Brief",
      "rendered_markdown" => "# Brief",
      "visibility" => "public",
      "origin_chat_session_id" => chat.id,
      "current_version_number" => 1
    )
    expect(body.fetch("repositories").map { |item| item.fetch("id") }).to eq([ repository.id ])
    expect(body.fetch("collaborators").map { |item| item.fetch("id") }).to eq([ collaborator.id ])
    expect(body).not_to have_key("markdown")
    expect(doc.current_version.markdown).to eq("# Brief")
  end

  it "lists docs visible through ownership, collaboration, and public repository access" do
    private_collab = create_design_doc(title: "Private shared")
    private_collab.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    public_doc = create_design_doc(title: "Public linked", visibility: "public")
    public_doc.repositories << repository
    create_design_doc(title: "Owner only")
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    get "/api/v1/app/design_docs"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("title") }).to contain_exactly("Public linked", "Private shared")
    expect(parse_body.fetch("filter_schema").map { |field| field.fetch("field") }).to include("repository_id", "owner_user_id", "state", "visibility", "title", "content", "created_at", "updated_at")
    expect(parse_body.fetch("smart_folders").map { |folder| folder.fetch("name") }).to include("My docs", "Recently updated")
  end

  it "returns decoded titles for legacy docs stored with HTML entities" do
    doc = create_design_doc(title: "Codebase Bug", markdown: "# Sweep")
    doc.update_column(:title, "Codebase Bug &amp; Inconsistency Sweep")
    sign_in_as(owner)

    get "/api/v1/app/design_docs"

    payload = parse_body.fetch("design_docs").find { |entry| entry.fetch("id") == doc.id }
    expect(payload.fetch("title")).to eq("Codebase Bug & Inconsistency Sweep")
  end

  it "returns default configurable table columns and lightweight row summaries" do
    doc = create_design_doc(title: "Table plan", markdown: "# Table plan\n\nDense index layout")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    doc.repositories << repository
    ::DesignDocs::CreateComment.call(
      design_doc: doc.reload,
      user: owner,
      attributes: { body: "Needs a table", start_offset: 0, end_offset: 12, selected_markdown: "# Table plan" }
    )
    sign_in_as(owner)

    get "/api/v1/app/design_docs"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("controls", "columns", "required").map { |column| column.fetch("key") }).to eq([ "title" ])
    expect(body.dig("controls", "columns", "optional").map { |column| column.fetch("key") }).to eq(%w[
      state repository owner collaborators comments latest_version updated_at actions
    ])
    expect(body.dig("preferences", "visible_columns")).to eq(%w[
      title state repository owner collaborators comments latest_version updated_at actions
    ])
    row = body.fetch("design_docs").find { |candidate| candidate.fetch("id") == doc.id }
    expect(row).to include(
      "display_id" => "DOC-#{doc.id}",
      "comments_count" => 1,
      "current_version_number" => 2,
      "preview_text" => "Dense index layout"
    )
    expect(row).not_to have_key("repository_ids")
    expect(row.fetch("collaborators").map { |user| user.fetch("id") }).to eq([ collaborator.id ])
  end

  it "sorts the global design docs list by an allowed column and reports the active sort" do
    later = create_design_doc(title: "Beta plan")
    earlier = create_design_doc(title: "Alpha plan")
    sign_in_as(owner)

    get "/api/v1/app/design_docs", params: { sort: "title", direction: "asc" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("sort")).to eq("column" => "title", "direction" => "asc")
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to eq([ earlier.id, later.id ])
  end

  it "paginates the global design docs list" do
    26.times { |index| create_design_doc(title: "Page doc #{index}") }
    sign_in_as(owner)

    get "/api/v1/app/design_docs", params: { page: 2 }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("design_docs").size).to eq(1)
    expect(parse_body.fetch("pagination")).to include("page" => 2, "per_page" => 25, "total" => 26, "total_pages" => 2)
  end

  it "sorts repository-scoped design docs without changing repository filtering" do
    public_beta = create_design_doc(title: "Beta repository plan", visibility: "public")
    public_alpha = create_design_doc(title: "Alpha repository plan", visibility: "public")
    unlinked = create_design_doc(title: "Aardvark unlinked", visibility: "public")
    public_beta.repositories << repository
    public_alpha.repositories << repository
    unlinked.repositories << Factories.repository(user: owner, owner: "acme", name: "other")
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    get "/api/v1/app/repositories/#{repository.id}/design_docs", params: { sort: "title", direction: "asc" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("sort")).to eq("column" => "title", "direction" => "asc")
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to eq([ public_alpha.id, public_beta.id ])
  end

  it "preloads summary associations for the index table instead of counting comments per row" do
    docs = 3.times.map do |index|
      doc = create_design_doc(title: "Indexed doc #{index}", markdown: "Body #{index}")
      doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
      ::DesignDocs::CreateComment.call(
        design_doc: doc.reload,
        user: owner,
        attributes: { body: "Comment #{index}", start_offset: 0, end_offset: 4, selected_markdown: "Body" }
      )
      doc
    end
    sign_in_as(owner)

    queries = capture_sql { get "/api/v1/app/design_docs" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("design_docs").pluck("id")).to include(*docs.map(&:id))
    comment_queries = queries.select { |sql| sql.match?(/\bFROM [`"]?design_doc_comments[`"]?/i) }
    expect(comment_queries.size).to be <= 1
    expect(queries.grep(/COUNT\(\*\).*design_doc_comments/i)).to be_empty
  end

  it "persists Design Docs visible column choices using dashboard preference storage" do
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/preferences", params: {
      preferences: {
        visible_columns: %w[state owner actions]
      }
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("preferences", "visible_columns")).to eq(%w[title state owner actions])
    expect(owner.reload.dashboard_preferences.dig("design_docs", "visible_columns")).to eq(%w[title state owner actions])
  end

  it "keeps archived docs out of the default list but visible through explicit state filters" do
    active = create_design_doc(title: "Active draft")
    archived = create_design_doc(title: "Archived draft", state: "archived")
    sign_in_as(owner)

    get "/api/v1/app/design_docs"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to include(active.id)
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).not_to include(archived.id)

    q = Base64.urlsafe_encode64(
      JSON.generate("and" => [ { "field" => "state", "op" => "is", "value" => "archived" } ]),
      padding: false
    )
    get "/api/v1/app/design_docs", params: { q: q }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to eq([ archived.id ])
  end

  it "does not render duplicate built-in smart folders when stale duplicates exist" do
    cache_store = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache_store)
    create_design_doc(title: "Owner only")
    sign_in_as(owner)

    SmartFolder.ensure_builtins_for_subject!("design_doc")
    my_docs = SmartFolder.builtins(:design_doc).find_by!(name: "My docs")
    SmartFolder.insert_all!([
      {
        name: my_docs.name,
        kind: my_docs.kind,
        subject_type: my_docs.subject_type,
        filter: my_docs.filter,
        position: my_docs.position + 1,
        user_id: nil,
        created_at: Time.current,
        updated_at: Time.current
      }
    ])

    get "/api/v1/app/design_docs"

    expect(response).to have_http_status(:ok)
    folder_names = parse_body.fetch("smart_folders").map { |folder| folder.fetch("name") }
    expect(folder_names.count("My docs")).to eq(1)
  end

  it "filters design docs by content through the shared FilterBar AST" do
    matching = create_design_doc(title: "Matching", markdown: "Operational queue health")
    create_design_doc(title: "Other", markdown: "Release notes")
    sign_in_as(owner)

    q = Base64.urlsafe_encode64(
      JSON.generate("and" => [ { "field" => "content", "op" => "matches", "value" => "queue health" } ]),
      padding: false
    )
    get "/api/v1/app/design_docs", params: { q: q }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to eq([ matching.id ])
  end

  it "filters design docs from a smart folder and routes saved folders back to Design Docs" do
    own_doc = create_design_doc(title: "Owned draft")
    public_doc = create_design_doc(title: "Accepted public", visibility: "public", state: "accepted")
    public_doc.repositories << repository
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    post "/api/v1/app/smart_folders", params: {
      subject_type: "design_doc",
      filter: { and: [ { field: "state", op: "is", value: "accepted" } ] }.to_json,
      smart_folder: { name: "Accepted docs" }
    }

    expect(response).to have_http_status(:created)
    folder = collaborator.smart_folders.find_by!(name: "Accepted docs")
    expect(parse_body.fetch("redirect_to")).to eq("/design_docs?smart_folder_id=#{folder.id}")

    get "/api/v1/app/design_docs", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("active_smart_folder_id")).to eq(folder.id)
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("title") }).to eq([ "Accepted public" ])
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("title") }).not_to include(own_doc.title)
  end

  it "returns a selected built-in as the effective editable preset" do
    owned = create_design_doc(title: "Owned draft")
    create_design_doc(title: "Someone else's draft", owner_user: collaborator)
    sign_in_as(owner)
    SmartFolder.ensure_builtins_for_subject!(DesignDocs::SmartFolders::SUBJECT)
    folder = SmartFolder.builtins(DesignDocs::SmartFolders::SUBJECT).find_by!(name: "My docs")

    get "/api/v1/app/design_docs", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("active_smart_folder_id")).to eq(folder.id)
    expect(parse_body.fetch("filter")).to eq(
      Filters::SmartFolderResolution.preset_tree("design_docs_mine")
    )
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to eq([ owned.id ])
  end

  it "adds a chip via the FilterBar without duplicating the active SmartFolder's own chip" do
    # FilterBar seeds its draft chip list from the server's already-merged
    # `filter`, so adding a chip resends the folder's own chip alongside it.
    # If the backend re-ANDs the SmartFolder's saved filter back in on top
    # of that, the folder's chip is duplicated. See DesignDocs::Filter and
    # Filters::BaseFilter.smart_folder_floor.
    matching = create_design_doc(title: "Accepted plan", markdown: "Operational queue health", state: "accepted")
    create_design_doc(title: "Accepted notes", markdown: "Release notes", state: "accepted")
    sign_in_as(owner)

    post "/api/v1/app/smart_folders", params: {
      subject_type: "design_doc",
      filter: { and: [ { field: "state", op: "is", value: "accepted" } ] }.to_json,
      smart_folder: { name: "Accepted docs" }
    }
    folder = owner.smart_folders.find_by!(name: "Accepted docs")

    q = Filters::QueryParam.encode(
      "and" => [
        { "field" => "state", "op" => "is", "value" => "accepted" },
        { "field" => "content", "op" => "matches", "value" => "queue health" }
      ]
    )

    get "/api/v1/app/design_docs", params: { smart_folder_id: folder.id, q: q }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("filter")).to eq(
      "and" => [
        { "field" => "state", "op" => "is", "value" => "accepted" },
        { "field" => "content", "op" => "matches", "value" => "queue health" }
      ]
    )
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("id") }).to eq([ matching.id ])
  end

  it "lists visible docs scoped to a repository" do
    public_doc = create_design_doc(title: "Repository plan", visibility: "public")
    public_doc.repositories << repository
    create_design_doc(title: "Unlinked public", visibility: "public")
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    get "/api/v1/app/repositories/#{repository.id}/design_docs"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("repository", "slug")).to eq("acme/widgets")
    expect(parse_body.fetch("design_docs").map { |doc| doc.fetch("title") }).to eq([ "Repository plan" ])
    expect(parse_body).not_to have_key("tabs")
  end

  it "denies private docs to users who are neither owners nor collaborators" do
    doc = create_design_doc
    sign_in_as(outsider)

    get "/api/v1/app/design_docs/#{doc.id}"

    expect(response).to have_http_status(:not_found)
  end

  it "resolves canonical DOC refs through the same visible scope as numeric ids" do
    doc = create_design_doc(title: "Slug route")
    sign_in_as(owner)

    get "/api/v1/app/design_docs/DOC-#{doc.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("design_doc", "id")).to eq(doc.id)
    expect(parse_body.dig("design_doc", "display_id")).to eq("DOC-#{doc.id}")
  end

  it "uses canonical DOC refs for nested comment creation without bypassing authorization" do
    doc = create_design_doc(markdown: "Alpha beta")
    sign_in_as(owner)

    post "/api/v1/app/design_docs/DOC-#{doc.id}/comments", params: {
      comment: {
        body: "Needs evidence",
        start_offset: 0,
        end_offset: 5,
        selected_markdown: "Alpha"
      }
    }

    expect(response).to have_http_status(:created)
    expect(parse_body.fetch("canonical_revision")).to eq(doc.reload.canonical_revision)
    expect(parse_body.dig("comment", "body")).to eq("Needs evidence")
  end

  it "keeps canonical DOC refs scoped to docs visible to the current user" do
    doc = create_design_doc(title: "Secret plan")
    sign_in_as(outsider)

    get "/api/v1/app/design_docs/DOC-#{doc.id}"

    expect(response).to have_http_status(:not_found)
  end

  describe "GET /api/v1/app/design_docs/:id/preview" do
    it "returns a compact preview with owner, collaborators, counts, and clamped body text" do
      doc = create_design_doc(title: "Checkout design", markdown: "# Checkout\n\n#{(['word'] * 150).join(' ')}")
      doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
      ::DesignDocs::CreateComment.call(
        design_doc: doc.reload,
        user: owner,
        attributes: { body: "Needs detail", start_offset: 0, end_offset: 9, selected_markdown: "# Checkout" }
      )
      sign_in_as(owner)

      get "/api/v1/app/design_docs/#{doc.id}/preview"

      expect(response).to have_http_status(:ok)
      body = parse_body.fetch("design_doc")
      expect(body).to include(
        "id" => doc.id,
        "display_id" => "DOC-#{doc.id}",
        "accessible" => true,
        "title" => "Checkout design",
        "visibility" => "private",
        "state" => "draft",
        "comments_count" => 1,
        "latest_version_number" => 2
      )
      expect(body.dig("owner", "id")).to eq(owner.id)
      expect(body.fetch("collaborators").map { |user| user.fetch("id") }).to eq([ collaborator.id ])
      expect(body.fetch("preview_text")).to end_with("…")
      expect(body.fetch("preview_text")).not_to include("syrus:")
      expect(body).not_to have_key("markdown")
      expect(body).not_to have_key("threads")
      expect(body).not_to have_key("suggestions")
    end

    it "does not leak title, owner, or content for docs the viewer cannot access" do
      doc = create_design_doc(title: "Secret plan")
      sign_in_as(outsider)

      get "/api/v1/app/design_docs/#{doc.id}/preview"

      expect(response).to have_http_status(:ok)
      body = parse_body.fetch("design_doc")
      expect(body).to eq("id" => doc.id, "display_id" => "DOC-#{doc.id}", "accessible" => false)
    end

    it "returns the same minimal unavailable shape for a nonexistent doc id" do
      sign_in_as(owner)

      get "/api/v1/app/design_docs/999999/preview"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("design_doc")).to eq("id" => 999999, "display_id" => "DOC-999999", "accessible" => false)
    end

    it "returns the same minimal unavailable shape for a nonexistent DOC ref" do
      sign_in_as(owner)

      get "/api/v1/app/design_docs/DOC-999999/preview"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("design_doc")).to eq("id" => 999999, "display_id" => "DOC-999999", "accessible" => false)
    end
  end

  it "lets owners autosave canonical markdown without creating a new version" do
    doc = create_design_doc(markdown: "v1")
    sign_in_as(owner)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          markdown: "v2",
          base_revision: doc.canonical_revision
        }
      }
    }.not_to change(DesignDocVersion, :count)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("canonical")
    expect(parse_body).not_to have_key("version")
    expect(doc.reload.markdown).to eq("v2")
    expect(doc.current_version.markdown).to eq("v1")
  end

  [ "", "marker-only" ].each do |candidate_kind|
    it "rejects a #{candidate_kind.presence || 'blank'} canonical autosave without changing content, anchors, or versions" do
      doc = create_design_doc(markdown: "Alpha beta gamma")
      suggestion = ::DesignDocs::CreateSuggestion.call(
        design_doc: doc,
        user: owner,
        attributes: { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "bravo" }
      ).suggestion
      candidate = if candidate_kind == "marker-only"
        DesignDocs::AnchorMarkers.range_start_marker(suggestion.anchor.marker_id) +
          DesignDocs::AnchorMarkers.range_end_marker(suggestion.anchor.marker_id)
      else
        ""
      end
      before = {
        markdown: doc.reload.markdown,
        current_version_id: doc.current_version_id,
        versions: doc.versions.count,
        suggestion: suggestion.reload.attributes,
        anchor: suggestion.anchor.reload.attributes
      }
      sign_in_as(owner)

      patch "/api/v1/app/design_docs/#{doc.id}", params: { design_doc: { markdown: candidate, checkpoint: true, base_revision: doc.canonical_revision } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
      expect(parse_body.dig("error", "message")).to include("visible body can't be blank")
      expect(doc.reload.markdown).to eq(before[:markdown])
      expect(doc.current_version_id).to eq(before[:current_version_id])
      expect(doc.versions.count).to eq(before[:versions])
      expect(suggestion.reload.attributes).to eq(before[:suggestion])
      expect(suggestion.anchor.reload.attributes).to eq(before[:anchor])
    end
  end

  it "lets owners archive a design doc without deleting its records" do
    doc = create_design_doc(markdown: "Alpha beta")
    comment = ::DesignDocs::CreateComment.call(
      design_doc: doc,
      user: owner,
      attributes: { body: "Keep this", start_offset: 0, end_offset: 5, selected_markdown: "Alpha" }
    ).comment
    sign_in_as(owner)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          state: "archived",
          base_revision: doc.canonical_revision
        }
      }
    }.not_to change(DesignDoc, :count)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("canonical")
    expect(parse_body).not_to have_key("design_doc")
    expect(doc.reload.state).to eq("archived")
    expect(DesignDoc.exists?(doc.id)).to be(true)
    expect(DesignDocVersion.where(design_doc_id: doc.id)).to exist
    expect(DesignDocComment.exists?(comment.id)).to be(true)
  end

  it "denies non-owner archive attempts" do
    doc = create_design_doc(markdown: "Alpha beta")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        state: "archived"
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(doc.reload.state).to eq("draft")
  end

  it "lets owners unarchive a design doc without unlocking content edits during the same request" do
    doc = create_design_doc(markdown: "Archived body", state: "archived")
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        state: "draft",
        base_revision: doc.canonical_revision
      }
    }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("canonical")
    expect(parse_body).not_to have_key("design_doc")
    expect(doc.reload.state).to eq("draft")

    doc.update!(state: "archived")
    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: { state: "draft" }
    }

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("revision_conflict")
    expect(doc.reload.state).to eq("archived")

    stale_revision = doc.canonical_revision
    doc.update!(title: "Changed while archived")
    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        state: "draft",
        base_revision: stale_revision
      }
    }

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("revision_conflict")
    expect(doc.reload.state).to eq("archived")

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        state: "draft",
        markdown: "Unexpected rewrite",
        base_revision: doc.canonical_revision
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(doc.reload.markdown).to eq("Archived body")
    expect(doc.state).to eq("archived")
  end

  it "keeps archived docs directly inspectable but read-only" do
    doc = create_design_doc(markdown: "Archived body", state: "archived")
    sign_in_as(owner)

    get "/api/v1/app/design_docs/#{doc.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("design_doc", "state")).to eq("archived")
    expect(parse_body.dig("design_doc", "rendered_markdown")).to eq("Archived body")
    expect(parse_body.fetch("design_doc")).not_to have_key("markdown")
    expect(parse_body.dig("design_doc", "permissions")).to include(
      "can_write_canonical" => false,
      "can_suggest" => false,
      "can_review_suggestions" => false,
      "can_archive" => false,
      "can_unarchive" => true
    )

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        markdown: "Unexpected rewrite"
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(doc.reload.markdown).to eq("Archived body")
  end

  it "lets owners checkpoint persisted working markdown as a new append-only version" do
    doc = create_design_doc(markdown: "v1")
    doc.update!(markdown: "v2")
    sign_in_as(owner)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          checkpoint: true,
          change_summary: "Revise body",
          base_revision: doc.canonical_revision
        }
      }
    }.to change(DesignDocVersion, :count).by(1)
      .and change(DesignDocSuggestion, :count).by(0)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("canonical")
    expect(parse_body.dig("version", "version_number")).to eq(2)
    expect(doc.reload.markdown).to eq("v2")
    expect(doc.current_version.markdown).to eq("v2")
    expect(doc.versions.order(:version_number).pluck(:markdown)).to eq(%w[v1 v2])
  end

  it "preserves hidden anchor markers when owners save the unchanged rendered markdown" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    comment_result = ::DesignDocs::CreateComment.call(
      design_doc: doc,
      user: owner,
      attributes: { body: "Needs evidence", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    )
    marked_markdown = doc.reload.markdown
    sign_in_as(owner)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          markdown: "Alpha beta gamma",
          change_summary: "No visible changes",
          base_revision: doc.canonical_revision
        }
      }
    }.not_to change(DesignDocVersion, :count)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("canonical")
    expect(doc.reload.markdown).to eq(marked_markdown)
    expect(doc.markdown).to include("<!-- syrus:range-start id=\"#{comment_result.anchor.marker_id}\" -->")
    expect(parse_body).not_to have_key("design_doc")
  end

  it "projects hidden anchor markers when owners save formatted visible markdown nearby" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    comment_result = ::DesignDocs::CreateComment.call(
      design_doc: doc,
      user: owner,
      attributes: { body: "Needs evidence", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    )
    marker_id = comment_result.anchor.marker_id
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        markdown: "Intro Alpha **beta** gamma",
        change_summary: "Format keyword",
        checkpoint: true,
        base_revision: doc.canonical_revision
      }
    }

    expect(response).to have_http_status(:ok)
    doc.reload
    expect(parse_body.fetch("mode")).to eq("canonical")
    expect(parse_body).not_to have_key("design_doc")
    expect(doc.markdown).to include("<!-- syrus:range-start id=\"#{marker_id}\" -->")
    expect(doc.markdown).to include("<!-- syrus:range-end id=\"#{marker_id}\" -->")
    expect(DesignDocs::AnchorMarkers.strip(doc.markdown)).to eq("Intro Alpha **beta** gamma")
    location = DesignDocs::AnchorMarkers.locate(markdown: doc.markdown, marker_id: marker_id, anchor_kind: "range")
    expect(location).to have_attributes(
      status: "active",
      selected_markdown: "beta"
    )
  end

  it "reanchors several pending ranges independently across editor reserialization" do
    original = <<~MARKDOWN
      # Revised plan

      - Alpha item
      3. Ordered item

      | Name | State |
      |:-----|------:|
      | Beta | Ready |

      Closing paragraph.
    MARKDOWN
    candidate = <<~MARKDOWN
      # Plan

        - Alpha item
      3. Ordered item

      | Name | State |
      | :--- | ---: |
      | Beta | Ready |

      Closing paragraph.
    MARKDOWN
    doc = create_design_doc(markdown: original)
    selections = [ "- Alpha item", "3. Ordered item", "Beta", "Closing paragraph." ]
    suggestions = selections.map do |selection|
      start_offset = DesignDocs::AnchorMarkers.strip(doc.reload.markdown).index(selection)
      DesignDocs::CreateSuggestion.call(
        design_doc: doc,
        user: owner,
        attributes: {
          start_offset: start_offset,
          end_offset: start_offset + selection.length,
          original_markdown: selection,
          proposed_markdown: "#{selection} revised"
        }
      ).suggestion
    end
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/#{doc.id}", params: { design_doc: { markdown: candidate, base_revision: doc.canonical_revision } }

    expect(response).to have_http_status(:ok)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq(candidate)
    alpha_marker = DesignDocs::AnchorMarkers.range_start_marker(suggestions.first.anchor.marker_id)
    expect(doc.markdown).to include("#{alpha_marker}\n  - Alpha item")
    ranges = suggestions.map do |suggestion|
      location = DesignDocs::AnchorMarkers.locate(
        markdown: doc.markdown,
        marker_id: suggestion.anchor.marker_id,
        anchor_kind: "range"
      )
      expect(location).to have_attributes(status: "active", selected_markdown: suggestion.original_markdown)
      [ location.start_offset, location.end_offset ]
    end
    expect(ranges.sort.each_cons(2).all? { |left, right| left.last <= right.first }).to be(true)
    rendered = Commonmarker.to_html(doc.markdown)
    expect(rendered).to include("<ul>", "<ol start=\"3\">")
    expect(rendered).to include("Alpha item", "Ordered item")
  end

  it "stales only an anchor whose selected Markdown cannot be placed" do
    doc = create_design_doc(markdown: "Alpha unique middle Omega")
    lost = DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: owner,
      attributes: { start_offset: 6, end_offset: 12, original_markdown: "unique", proposed_markdown: "distinct" }
    ).suggestion
    omega_offset = DesignDocs::AnchorMarkers.strip(doc.reload.markdown).index("Omega")
    kept = DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: owner,
      attributes: { start_offset: omega_offset, end_offset: omega_offset + 5, original_markdown: "Omega", proposed_markdown: "Final" }
    ).suggestion
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/#{doc.id}", params: { design_doc: { markdown: "Alpha replacement middle Omega", base_revision: doc.canonical_revision } }

    expect(response).to have_http_status(:ok)
    expect(lost.reload).to have_attributes(state: "stale", conflict_reason: /could not be placed unambiguously/)
    expect(lost.anchor.reload.status).to eq("stale")
    expect(doc.reload.markdown).not_to include(lost.anchor.marker_id)
    expect(kept.reload.state).to eq("pending")
    expect(DesignDocs::AnchorMarkers.locate(markdown: doc.markdown, marker_id: kept.anchor.marker_id, anchor_kind: "range")).to have_attributes(
      status: "active",
      selected_markdown: "Omega"
    )
  end

  it "does not write formatting-only editor serialization changes" do
    stored = "- Alpha  \n\n| Name |\n|:-----|\n| Beta |"
    candidate = "  - Alpha\n\n| Name |\n| :--- |\n| Beta |"
    doc = create_design_doc(markdown: stored)
    untouched_at = 2.days.ago.change(usec: 0)
    doc.update_column(:updated_at, untouched_at)
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/#{doc.id}", params: { design_doc: { markdown: candidate, base_revision: doc.canonical_revision } }

    expect(response).to have_http_status(:ok)
    expect(doc.reload).to have_attributes(markdown: stored, updated_at: untouched_at)
  end

  it "stores range markers after list syntax while retaining logical selection offsets" do
    markdown = "- Alpha item\n\n3. Ordered item"
    doc = create_design_doc(markdown: markdown)
    ordered_start = markdown.index("3. Ordered item")

    result = DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: owner,
      attributes: {
        start_offset: 0,
        end_offset: ordered_start,
        original_markdown: markdown[0...ordered_start],
        proposed_markdown: "- Revised item\n\n"
      }
    )

    marker = DesignDocs::AnchorMarkers.range_start_marker(result.suggestion.anchor.marker_id)
    end_marker = DesignDocs::AnchorMarkers.range_end_marker(result.suggestion.anchor.marker_id)
    expect(doc.reload.markdown).to start_with("#{marker}\n- Alpha item")
    expect(doc.markdown).to include("\n#{end_marker}\n3. Ordered item")
    expect(DesignDocs::AnchorMarkers.locate(markdown: doc.markdown, marker_id: result.suggestion.anchor.marker_id, anchor_kind: "range")).to have_attributes(
      start_offset: 0,
      end_offset: ordered_start,
      selected_markdown: markdown[0...ordered_start]
    )
    rendered = Commonmarker.to_html(doc.markdown)
    expect(rendered).to include("<ul>", "<ol start=\"3\">")
  end

  it "turns collaborator markdown edits into suggestions without mutating canonical markdown" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          markdown: "Hello Syrus",
          start_offset: 6,
          end_offset: 11,
          selected_markdown: "world",
          change_summary: "Use product name"
        }
      }
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    suggestion = DesignDocSuggestion.last
    expect(parse_body.fetch("mode")).to eq("suggestion")
    expect(parse_body.dig("suggestion", "id")).to eq(suggestion.id)
    expect(parse_body.dig("suggestion", "anchor")).to include(
      "anchor_kind" => "range",
      "status" => "active",
      "start_offset" => 6,
      "end_offset" => 11,
      "selected_markdown" => "world",
      "selected_text" => "world"
    )
    expect(suggestion).to have_attributes(
      suggested_by_kind: "user",
      suggested_by_user: collaborator,
      original_markdown: "world",
      suggested_markdown: "Syrus",
      proposed_markdown: "Syrus"
    )
    expect(doc.reload.markdown).to include("<!-- syrus:range-start id=\"#{suggestion.anchor.marker_id}\" -->")
    expect(parse_body).not_to have_key("design_doc")
    expect(DesignDocs::AnchorMarkers.strip(doc.markdown)).to eq("Hello world")
  end

  it "autosaves collaborator suggestions by updating one pending draft suggestion" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: 0,
          end_offset: 11,
          original_markdown: "Hello world",
          proposed_markdown: "Hello Syrus",
          autosave: true
        }
      }
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocVersion, :count).by(0)

    suggestion = DesignDocSuggestion.last
    expect(response).to have_http_status(:created)
    expect(parse_body).not_to have_key("version")
    expect(suggestion.provenance).to include(
      "autosave" => true,
      "suggested_by_user_id" => collaborator.id,
      "actor_kind" => "user"
    )

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: 0,
          end_offset: 11,
          original_markdown: "Hello world",
          proposed_markdown: "Hello product",
          autosave: true
        }
      }
    }.not_to change(DesignDocSuggestion, :count)

    expect(response).to have_http_status(:created)
    expect(suggestion.reload).to have_attributes(
      state: "pending",
      original_markdown: "Hello world",
      proposed_markdown: "Hello product",
      suggested_by_kind: "user",
      suggested_by_user: collaborator
    )
    expect(suggestion.provenance).to include("autosave" => true)
    expect(suggestion.provenance).to have_key("autosaved_at")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
    expect(doc.markdown).not_to include("syrus:range-start")

    sign_in_as(owner)
    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.to change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("version", "version_number")).to eq(2)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello product")
  end

  # Regression: accepting an autosave suggestion (which has no marker in the
  # body) rebuilt the body from AnchorMarkers.strip, removing every other
  # anchor's marker. An anchor with a pending suggestion then read as missing
  # and refresh_active_anchors! marked that suggestion stale, though its text
  # was elsewhere and untouched.
  it "keeps an unrelated pending suggestion when an autosave suggestion is accepted" do
    doc = create_design_doc(markdown: "Hello world. Second line.")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: { start_offset: 13, end_offset: 25, original_markdown: "Second line.", proposed_markdown: "Last line." }
    }
    marked = DesignDocSuggestion.last
    expect(doc.reload.markdown).to include("syrus:range-start id=\"#{marked.anchor.marker_id}\"")

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: { start_offset: 0, end_offset: 12, original_markdown: "Hello world.", proposed_markdown: "Hello Syrus.", autosave: true }
    }
    autosaved = DesignDocSuggestion.last
    expect(autosaved.provenance).to include("autosave" => true)

    sign_in_as(owner)
    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{autosaved.id}/accept"
    expect(response).to have_http_status(:ok)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello Syrus. Second line.")

    expect(marked.reload.state).to eq("pending")
    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{marked.id}/accept"
    expect(response).to have_http_status(:ok)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello Syrus. Last line.")
  end

  # Regression (found by DesignDocsModel.SuggestionAccept): replace_range
  # splices between raw offsets that stop *before* markers at a boundary, so
  # an anchor ending exactly where the accepted range starts lost its end
  # marker, and its pending suggestion went stale.
  it "keeps an adjacent pending suggestion that ends where the accepted one starts" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: { start_offset: 0, end_offset: 5, original_markdown: "Hello", proposed_markdown: "Howdy" }
    }
    first = DesignDocSuggestion.last
    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: { start_offset: 5, end_offset: 11, original_markdown: " world", proposed_markdown: " there" }
    }
    second = DesignDocSuggestion.last
    expect(second).not_to eq(first)

    sign_in_as(owner)
    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{second.id}/accept"
    expect(response).to have_http_status(:ok)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello there")

    expect(first.reload.state).to eq("pending")
    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{first.id}/accept"
    expect(response).to have_http_status(:ok)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Howdy there")
  end

  it "turns public repository member markdown edits into suggestions without mutating canonical markdown" do
    doc = create_design_doc(markdown: "Hello world", visibility: "public")
    doc.repositories << repository
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          markdown: "Hello Syrus",
          start_offset: 6,
          end_offset: 11,
          selected_markdown: "world",
          change_summary: "Use product name"
        }
      }
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    suggestion = DesignDocSuggestion.last
    expect(parse_body.fetch("mode")).to eq("suggestion")
    expect(suggestion).to have_attributes(
      suggested_by_kind: "user",
      suggested_by_user: collaborator,
      original_markdown: "world",
      proposed_markdown: "Syrus"
    )
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
  end

  it "turns admin non-owner markdown edits into suggestions instead of canonical versions" do
    doc = create_design_doc(markdown: "Hello world")
    sign_in_as(admin)

    expect {
      patch "/api/v1/app/design_docs/#{doc.id}", params: {
        design_doc: {
          markdown: "Hello admin",
          start_offset: 6,
          end_offset: 11,
          selected_markdown: "world",
          change_summary: "Admin proposal"
        }
      }
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("suggestion")
    expect(DesignDocSuggestion.last).to have_attributes(suggested_by_kind: "user", suggested_by_user: admin)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
  end

  it "prevents a direct service call from creating a canonical non-owner markdown edit" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)

    expect {
      result = DesignDocs::Update.call(
        design_doc: doc,
        user: collaborator,
        actor_kind: "user",
        attributes: {
          markdown: "Hello Syrus",
          start_offset: 6,
          end_offset: 11,
          selected_markdown: "world",
          change_summary: "Service bypass attempt"
        }
      )

      expect(result.mode).to eq("suggestion")
      expect(result.suggestion).to have_attributes(suggested_by_kind: "user", suggested_by_user: collaborator)
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
  end

  it "enforces agent write restrictions from server-side auth context even when params claim a user actor" do
    doc = create_design_doc(markdown: "canonical")
    owner.generate_api_token!

    expect {
      patch(
        "/api/v1/app/design_docs/#{doc.id}",
        params: {
          actor_kind: "user",
          design_doc: {
            markdown: "agent rewrite",
            change_summary: "Agent proposal"
          }
        },
        headers: { "Authorization" => "Bearer #{owner.api_token}" }
      )
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("mode")).to eq("suggestion")
    expect(DesignDocSuggestion.last.suggested_by_kind).to eq("agent")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("canonical")
  end

  it "creates anchored comment threads with hidden markers and lets only owners resolve them" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
        comment: {
          body: "Needs evidence",
          start_offset: 6,
          end_offset: 10,
          selected_markdown: "beta"
        }
      }
    }.to change(DesignDocThread, :count).by(1)
      .and change(DesignDocComment, :count).by(1)
      .and change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:created)
    thread = DesignDocThread.last
    expect(parse_body.dig("thread", "anchor")).to include(
      "anchor_kind" => "range",
      "selected_text" => "beta"
    )
    expect(parse_body.dig("comment", "body")).to eq("Needs evidence")
    expect(parse_body).not_to have_key("design_doc")
    expect(doc.reload.markdown).to include("<!-- syrus:range-start id=\"#{thread.anchor.marker_id}\" -->")

    post "/api/v1/app/design_docs/#{doc.id}/threads/#{thread.id}/resolve"
    expect(response).to have_http_status(:forbidden)

    sign_in_as(owner)
    post "/api/v1/app/design_docs/#{doc.id}/threads/#{thread.id}/resolve"

    expect(response).to have_http_status(:ok)
    expect(thread.reload).to have_attributes(state: "resolved", resolved_by_user: owner)
  end

  it "reanchors comment offsets when selected text uniquely identifies the intended range" do
    doc = create_design_doc(markdown: "# Backlog\n\n- triaging queued work before the target.\n\n## Open Questions\n\n- Should backlogged Jobs be owned, claimed, both, or neither by default?")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)
    selected = "Should backlogged Jobs be owned, claimed, both, or neither by default?"

    post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
      comment: {
        body: "Clarify this",
        start_offset: doc.markdown.index("triaging"),
        end_offset: doc.markdown.index("triaging") + selected.length,
        selected_text: selected
      }
    }

    expect(response).to have_http_status(:created)
    anchor = DesignDocThread.last.anchor
    expect(parse_body.dig("thread", "anchor")).to include(
      "start_offset" => doc.markdown.index(selected),
      "end_offset" => doc.markdown.index(selected) + selected.length,
      "selected_text" => selected
    )
    expect(DesignDocs::AnchorMarkers.locate(markdown: doc.reload.markdown, marker_id: anchor.marker_id, anchor_kind: "range").selected_markdown).to eq(selected)
  end

  it "accepts WYSIWYG comment anchors whose markdown slice differs from rendered selected text" do
    doc = create_design_doc(markdown: "Alpha **beta** gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)
    selected_markdown = "beta** gamma"

    post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
      comment: {
        body: "Clarify this",
        start_offset: doc.markdown.index("beta"),
        end_offset: doc.markdown.index("beta") + selected_markdown.length,
        selected_markdown: selected_markdown,
        selected_text: "beta gamma"
      }
    }

    expect(response).to have_http_status(:created)
    anchor = DesignDocThread.last.anchor
    expect(parse_body.dig("thread", "anchor")).to include(
      "start_offset" => doc.markdown.index("beta"),
      "end_offset" => doc.markdown.index("beta") + selected_markdown.length,
      "selected_markdown" => selected_markdown,
      "selected_text" => "beta gamma"
    )
    expect(DesignDocs::AnchorMarkers.locate(markdown: doc.reload.markdown, marker_id: anchor.marker_id, anchor_kind: "range").selected_markdown).to eq(selected_markdown)
  end

  it "rejects ambiguous mismatched comment anchors without mutating canonical markdown" do
    doc = create_design_doc(markdown: "Repeat target\n\nEarlier text\n\nRepeat target")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    original_markdown = doc.markdown
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
        comment: {
          body: "Clarify this",
          start_offset: doc.markdown.index("Earlier"),
          end_offset: doc.markdown.index("Earlier") + "Repeat target".length,
          selected_text: "Repeat target"
        }
      }
    }.not_to change(DesignDocThread, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to include("appears multiple times")
    expect(doc.reload.markdown).to eq(original_markdown)
  end

  it "adds replies to an existing comment thread without creating a new anchor marker" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    result = ::DesignDocs::CreateComment.call(
      design_doc: doc,
      user: collaborator,
      attributes: { body: "Needs evidence", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    )
    marked_markdown = doc.reload.markdown
    sign_in_as(owner)
    allow(AppEvents).to receive(:broadcast)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
        comment: {
          body: "Added context",
          thread_id: result.thread.id
        }
      }
    }.to change(DesignDocComment, :count).by(1)
      .and change(DesignDocThread, :count).by(0)
      .and change(DesignDocAnchor, :count).by(0)
      .and change(DesignDocVersion, :count).by(0)

    expect(response).to have_http_status(:created)
    expect(parse_body.dig("thread", "id")).to eq(result.thread.id)
    expect(parse_body.dig("comment", "body")).to eq("Added context")
    expect(parse_body.fetch("version")).to be_nil
    expect(doc.reload.markdown).to eq(marked_markdown)
    expect(result.thread.comments.order(:created_at, :id).pluck(:body)).to eq([ "Needs evidence", "Added context" ])
    expect(AppEvents).to have_received(:broadcast).with(user: owner, type: "design_doc.updated", resource: "design_doc", id: doc.id, changed: [ "comments" ])
    expect(AppEvents).to have_received(:broadcast).with(user: collaborator, type: "design_doc.updated", resource: "design_doc", id: doc.id, changed: [ "comments" ])
    expect(AppEvents).not_to have_received(:broadcast).with(user: outsider, type: "design_doc.updated", resource: "design_doc", id: doc.id, changed: [ "comments" ])
  end

  it "returns queued @syrus agent run state when a new comment mentions the agent" do
    owner.update!(agent_provider: "codex", codex_api_key: "sk-test")
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
        comment: {
          body: "@Syrus suggest clearer wording",
          start_offset: 6,
          end_offset: 10,
          selected_markdown: "beta"
        }
      }
    }.to change(DesignDocs::DesignDocAgentRun, :count).by(1)
      .and have_enqueued_job(DesignDocs::AgentRunJob)

    expect(response).to have_http_status(:created)
    run = DesignDocs::DesignDocAgentRun.last
    expect(parse_body.dig("thread", "agent_run")).to include(
      "id" => run.id,
      "status" => "queued",
      "triggering_comment_id" => run.triggering_comment_id
    )
    expect(parse_body.dig("comment", "design_doc_agent_run_id")).to be_nil
  end

  it "returns anchored active comment and suggestion threads from the document detail API" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    comment_result = ::DesignDocs::CreateComment.call(
      design_doc: doc,
      user: collaborator,
      attributes: { body: "Needs evidence", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    )
    suggestion_result = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc.reload,
      user: collaborator,
      attributes: { start_offset: 11, end_offset: 16, original_markdown: "gamma", proposed_markdown: "delta" }
    )
    suggestion_thread = suggestion_result.suggestion.thread
    suggestion_thread.comments.create!(author_kind: "user", author_user: owner, body: "Why this wording?")
    sign_in_as(owner)

    get "/api/v1/app/design_docs/#{doc.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body.fetch("design_doc")
    expect(body.fetch("rendered_markdown")).to eq("Alpha beta gamma")
    expect(body.fetch("threads").first).to include(
      "id" => comment_result.thread.id,
      "state" => "open"
    )
    expect(body.dig("threads", 0, "comments", 0)).to include(
      "id" => comment_result.comment.id,
      "body" => "Needs evidence"
    )
    expect(body.fetch("suggestions").first).to include(
      "id" => suggestion_result.suggestion.id,
      "state" => "pending",
      "proposed_markdown" => "delta",
      "change_type" => "replace"
    )
    expect(body.dig("suggestions", 0, "thread_id")).to eq(suggestion_thread.id)
    expect(body.fetch("threads").find { |thread| thread.fetch("id") == suggestion_thread.id }.dig("comments", 0)).to include(
      "body" => "Why this wording?"
    )
    expect(body.fetch("permissions")).to include(
      "can_write_canonical" => true,
      "can_suggest" => true,
      "can_review_suggestions" => true
    )
  end

  it "creates suggestion threads that accept replies and leave active suggestions after replies" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: 11,
          end_offset: 16,
          original_markdown: "gamma",
          proposed_markdown: "delta",
          change_summary: "Use newer name"
        }
      }
    }.to change(DesignDocSuggestion, :count).by(1)
      .and change(DesignDocThread, :count).by(1)

    expect(response).to have_http_status(:created)
    suggestion = DesignDocSuggestion.last
    expect(parse_body.dig("suggestion", "thread_id")).to eq(suggestion.thread.id)
    expect(parse_body.dig("thread", "id")).to eq(suggestion.thread.id)

    post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
      comment: {
        body: "Agreed",
        thread_id: suggestion.thread.id
      }
    }

    expect(response).to have_http_status(:created)
    expect(parse_body.dig("thread", "id")).to eq(suggestion.thread.id)
    expect(parse_body.dig("comment", "body")).to eq("Agreed")
    expect(parse_body.dig("thread", "comments", 0, "body")).to eq("Agreed")
  end

  it "repairs legacy pending suggestions without threads before detail serialization" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    anchor = doc.anchors.create!(
      marker_id: SecureRandom.uuid,
      anchor_key: SecureRandom.uuid,
      anchor_kind: "range",
      design_doc_version: doc.current_version,
      start_offset: 11,
      end_offset: 16,
      last_known_start_offset: 11,
      last_known_end_offset: 16,
      selected_markdown: "gamma",
      selected_text: "gamma",
      status: "active"
    )
    suggestion = doc.suggestions.create!(
      anchor: anchor,
      base_version: doc.current_version,
      suggested_by_kind: "user",
      suggested_by_user: owner,
      original_markdown: "gamma",
      suggested_markdown: "delta",
      proposed_markdown: "delta",
      change_type: "replace"
    )
    sign_in_as(owner)

    expect {
      get "/api/v1/app/design_docs/#{doc.id}"
    }.to change(DesignDocThread, :count).by(1)

    expect(response).to have_http_status(:ok)
    thread_id = parse_body.dig("design_doc", "suggestions", 0, "thread_id")
    expect(thread_id).to eq(suggestion.reload.thread.id)

    post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
      comment: {
        body: "Reply after repair",
        thread_id: thread_id
      }
    }

    expect(response).to have_http_status(:created)
    expect(parse_body.dig("thread", "id")).to eq(thread_id)
    expect(parse_body.dig("comment", "body")).to eq("Reply after repair")
  end

  it "removes suggestions from the pending detail set after owner review" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: owner,
      attributes: { start_offset: 11, end_offset: 16, original_markdown: "gamma", proposed_markdown: "delta" }
    ).suggestion
    sign_in_as(owner)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/reject"

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("design_doc")
    expect(parse_body.dig("suggestion", "state")).to eq("rejected")
  end

  it "serializes non-owner design doc permissions for suggestion-only review flows" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    get "/api/v1/app/design_docs/#{doc.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("design_doc", "permissions")).to include(
      "can_write_canonical" => false,
      "can_suggest" => true,
      "can_review_suggestions" => false
    )
  end

  it "serializes preloaded thread comments without re-querying each thread" do
    doc = create_design_doc(markdown: "Alpha beta gamma delta")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    3.times do |index|
      ::DesignDocs::CreateComment.call(
        design_doc: doc.reload,
        user: collaborator,
        attributes: {
          body: "Comment #{index}",
          start_offset: index,
          end_offset: index + 1,
          selected_markdown: DesignDocs::AnchorMarkers.strip(doc.markdown)[index]
        }
      )
    end
    sign_in_as(owner)

    queries = capture_sql { get "/api/v1/app/design_docs/#{doc.id}" }

    expect(response).to have_http_status(:ok)
    comment_loads = queries.grep(/FROM "?design_doc_comments"?/i)
    expect(comment_loads.size).to eq(1)
    expect(parse_body.dig("design_doc", "threads").flat_map { |thread| thread.fetch("comments") }.size).to eq(3)
  end

  it "accepts owner-reviewed suggestions server-side when the anchored original text still matches" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: {
        start_offset: 6,
        end_offset: 11,
        original_markdown: "world",
        proposed_markdown: "Syrus",
        change_type: "replace",
        change_summary: "Use product name"
      }
    }
    expect(response).to have_http_status(:created)
    suggestion = DesignDocSuggestion.last
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
    expect(suggestion.provenance).to include("suggested_by_user_id" => collaborator.id)

    sign_in_as(owner)
    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.to change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("suggestion", "state")).to eq("accepted")
    expect(parse_body.dig("version", "version_number")).to eq(3)
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello Syrus")
    expect(doc.markdown).not_to include(suggestion.anchor.marker_id)
    expect(suggestion.anchor.reload.status).to eq("stale")
  end

  it "returns an actionable conflict without side effects when reviewing a marker-only canonical body" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 11, original_markdown: "world", proposed_markdown: "Syrus" }
    ).suggestion
    marker_only = DesignDocs::AnchorMarkers.range_start_marker(suggestion.anchor.marker_id) +
      DesignDocs::AnchorMarkers.range_end_marker(suggestion.anchor.marker_id)
    doc.update_column(:markdown, marker_only)
    before = {
      current_version_id: doc.current_version_id,
      versions: doc.versions.count,
      suggestion: suggestion.reload.attributes,
      anchor: suggestion.anchor.reload.attributes
    }
    sign_in_as(owner)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("blank_canonical_body")
    expect(parse_body.dig("error", "message")).to include("Restore nonblank content")
    expect(doc.reload.markdown).to eq(marker_only)
    expect(doc.current_version_id).to eq(before[:current_version_id])
    expect(doc.versions.count).to eq(before[:versions])
    expect(suggestion.reload.attributes).to eq(before[:suggestion])
    expect(suggestion.anchor.reload.attributes).to eq(before[:anchor])
  end

  it "classifies block-level heading suggestions and accepts them once into canonical markdown" do
    doc = create_design_doc(markdown: "# Old Title\n\n## Problem\n\nBody")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: {
        start_offset: 0,
        end_offset: "# Old Title".length,
        original_markdown: "# Old Title",
        proposed_markdown: "# New Title\n\n## Context\n\nAdded",
        change_type: "replace",
        change_summary: "Replace title and add context"
      }
    }

    expect(response).to have_http_status(:created)
    suggestion = DesignDocSuggestion.last
    expect(parse_body.dig("suggestion", "render_mode")).to eq("block")
    expect(suggestion).to have_attributes(render_mode: "block")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("# Old Title\n\n## Problem\n\nBody")

    sign_in_as(owner)
    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.to change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("suggestion", "state")).to eq("accepted")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("# New Title\n\n## Context\n\nAdded\n\n## Problem\n\nBody")
  end

  it "rejects suggestions that select only part of Markdown heading syntax" do
    doc = create_design_doc(markdown: "# Network-Transparent MCP Tools for Local Mode\n\n## Problem\n\nBody")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    partial_end = doc.markdown.index("## Problem") + "## P".length
    original_markdown = doc.markdown
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: 0,
          end_offset: partial_end,
          original_markdown: doc.markdown[0...partial_end],
          proposed_markdown: "# Replacement\n\n## Problem\n\nBody",
          change_type: "replace"
        }
      }
    }.not_to change(DesignDocSuggestion, :count)

    expect(response).to have_http_status(:unprocessable_content)
    message = parse_body.dig("error", "message")
    expect(message).to include("cannot select only part of Markdown block syntax")
    expect(message).to include("The containing heading section \"Network-Transparent MCP Tools for Local Mode\" runs from offset 0 to #{original_markdown.length}")
    expect(message).to include("retry with start_offset 0 and end_offset #{original_markdown.length}")
    expect(message).to include("supply original_markdown and let the tool resolve it for you")
    expect(doc.reload.markdown).to eq(original_markdown)
  end

  it "rejects overlapping pending suggestions instead of rendering nested active ranges" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    existing = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "bravo" }
    ).suggestion
    original_markdown = doc.reload.markdown
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: 8,
          end_offset: 16,
          original_markdown: "ta gamma",
          proposed_markdown: "overlap",
          change_type: "replace"
        }
      }
    }.not_to change(DesignDocSuggestion, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("pending_suggestion_overlap")
    expect(parse_body.dig("error", "message")).to include("overlaps pending suggestion ##{existing.id}")
    expect(doc.reload.markdown).to eq(original_markdown)
  end

  it "allows pending suggestions whose ranges only touch at a boundary" do
    doc = create_design_doc(markdown: "Alpha beta gamma")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "bravo" }
    )
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: { start_offset: 10, end_offset: 16, original_markdown: " gamma", proposed_markdown: " delta" }
      }
    }.to change(DesignDocSuggestion, :count).by(1)

    expect(response).to have_http_status(:created)
  end

  it "provides the pending-overlap error message in every backend locale" do
    translations = {
      en: "overlaps pending suggestion #42; accept or reject it first",
      de: "überschneidet sich mit dem ausstehenden Vorschlag #42; nimm ihn zuerst an oder lehne ihn ab",
      la: "cum propositione pendente #42 congruit; eam prius accipe aut reice"
    }

    translations.each do |locale, message|
      expect(I18n.t("design_docs.errors.pending_suggestion_overlap", locale: locale, suggestion_id: 42)).to eq(message)
    end
  end

  it "prevents admin non-owners from accepting suggestions into canonical markdown" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 11, original_markdown: "world", proposed_markdown: "Syrus" }
    ).suggestion
    sign_in_as(admin)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.not_to change(DesignDocVersion, :count)

    expect(response).to have_http_status(:forbidden)
    expect(suggestion.reload.state).to eq("pending")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
  end

  it "rejects suggestions without mutating canonical markdown" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 11, original_markdown: "world", proposed_markdown: "Syrus" }
    ).suggestion
    marked_markdown = doc.reload.markdown
    sign_in_as(owner)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/reject"
    }.to change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(suggestion.reload.state).to eq("rejected")
    expect(doc.reload.markdown).to eq(DesignDocs::AnchorMarkers.strip(marked_markdown))
    expect(DesignDocs::AnchorMarkers.strip(doc.markdown)).to eq("Hello world")
    expect(doc.markdown).not_to include(suggestion.anchor.marker_id)
    expect(suggestion.anchor.reload.status).to eq("stale")
  end

  it "marks suggestions stale when the anchored original text changed before owner acceptance" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 11, original_markdown: "world", proposed_markdown: "Syrus" }
    ).suggestion
    doc.update!(markdown: doc.markdown.sub("world", "earth"))
    sign_in_as(owner)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.to change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:conflict)
    expect(parse_body).to include(
      "error" => include(
        "code" => "conflict",
        "message" => include("Original text no longer matches anchor")
      )
    )
    expect(suggestion.reload.state).to eq("stale")
    expect(suggestion.anchor.reload.status).to eq("stale")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello earth")
    expect(doc.markdown).not_to include(suggestion.anchor.marker_id)
  end

  it "marks suggestions conflicted when their anchor markers are missing" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 11, original_markdown: "world", proposed_markdown: "Syrus" }
    ).suggestion
    doc.update!(markdown: DesignDocs::AnchorMarkers.strip(doc.markdown))
    sign_in_as(owner)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.not_to change(DesignDocVersion, :count)

    expect(response).to have_http_status(:conflict)
    expect(parse_body).to include(
      "error" => include(
        "code" => "conflict",
        "message" => include("Anchor marker is missing")
      )
    )
    expect(suggestion.reload.state).to eq("conflict")
    expect(suggestion.anchor.reload.status).to eq("missing")
  end

  it "rejects a stale pre-accept canonical autosave without overwriting accepted text" do
    doc = create_design_doc(markdown: "# Plan\n\nUse the `old` command.\n\n- Keep the old item")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: {
        start_offset: doc.markdown.index("old item"),
        end_offset: doc.markdown.index("old item") + "old item".length,
        original_markdown: "old item",
        proposed_markdown: "accepted item"
      }
    ).suggestion
    stale_revision = doc.reload.canonical_revision
    stale_markdown = DesignDocs::AnchorMarkers.strip(doc.markdown).sub("# Plan", "# Edited plan")
    sign_in_as(owner)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    expect(response).to have_http_status(:ok)

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: { markdown: stale_markdown, base_revision: stale_revision }
    }

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("revision_conflict")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to include("- Keep the accepted item")
    expect(DesignDocs::AnchorMarkers.strip(doc.markdown)).not_to include("# Edited plan")
  end

  it "rejects an autosave derived before an intervening title update" do
    doc = create_design_doc(title: "Original title", markdown: "# Plan\n\nOriginal body")
    stale_revision = doc.canonical_revision
    sign_in_as(owner)

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: { title: "Current title", base_revision: doc.canonical_revision }
    }
    expect(response).to have_http_status(:ok)

    patch "/api/v1/app/design_docs/#{doc.id}", params: {
      design_doc: {
        title: "Original title",
        markdown: "# Plan\n\nStale autosave body",
        base_revision: stale_revision
      }
    }

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("revision_conflict")
    expect(doc.reload).to have_attributes(title: "Current title", markdown: "# Plan\n\nOriginal body")
  end

  it "accepts a suggestion whose range partially overlaps an existing comment anchor over the title, safely reprojecting the comment" do
    doc = create_design_doc(markdown: "# Checkout Flow\n\nDetails go here.")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
      comment: {
        body: "Careful with this phrase",
        start_offset: 11,
        end_offset: 20,
        selected_markdown: "Flow\n\nDet"
      }
    }
    expect(response).to have_http_status(:created)
    comment_anchor = doc.reload.threads.order(:id).last.anchor

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: {
        start_offset: 0,
        end_offset: 15,
        original_markdown: "# Checkout Flow",
        proposed_markdown: "# Billing Flow",
        change_type: "replace"
      }
    }
    expect(response).to have_http_status(:created)
    suggestion = DesignDocSuggestion.order(:id).last
    sign_in_as(owner)

    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("suggestion", "state")).to eq("accepted")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("# Billing Flow\n\nDetails go here.")
    expect { DesignDocs::NormalizeAnchorMarkers.call(design_doc: doc) }.not_to raise_error

    comment_anchor.reload
    expect(comment_anchor.status).to eq("active")
    reprojected = DesignDocs::AnchorMarkers.strip(doc.markdown)[comment_anchor.last_known_start_offset...comment_anchor.last_known_end_offset]
    expect(reprojected).to eq("Flow\n\nDet")
  end

  it "accepts despite an unrelated orphan marker and removes the fragment" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    suggestion = ::DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 11, original_markdown: "world", proposed_markdown: "Syrus" }
    ).suggestion
    doc.update!(markdown: doc.markdown + DesignDocs::AnchorMarkers.range_start_marker("preexisting-corruption"))
    sign_in_as(owner)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion.id}/accept"
    }.to change(DesignDocVersion, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(suggestion.reload.state).to eq("accepted")
    expect(doc.reload.markdown).not_to include("preexisting-corruption")
  end

  it "accepts DOC-25-style chunked suggestions without leaving reviewed range markers in canonical markdown" do
    original = [
      "# Distributed Parallel Grader Execution",
      "",
      "This design keeps grader execution readable while workers scale out.",
      "",
      "## Goals",
      "",
      "The workflow should fan out required graders and collect every result.",
      "",
      "## Scheduling",
      "",
      "Each grader run should claim capacity independently.",
      "",
      "## Collection",
      "",
      "The collector waits for all required graders before continuing."
    ].join("\n")
    expected_after_opening = original.sub(
      "# Distributed Parallel Grader Execution\n\nThis design keeps grader execution readable while workers scale out.",
      "# Distributed Parallel Grader Execution\n\nThis design makes grader fanout explicit, bounded, and observable while workers scale out."
    )
    expected_after_goals = expected_after_opening.sub(
      "The workflow should fan out required graders and collect every result.",
      "The workflow fans out required graders, records immutable results, and collects every required verdict."
    )
    expected_final = expected_after_goals.sub(
      "Each grader run should claim capacity independently.\n\n## Collection\n\nThe collector waits for all required graders before continuing.",
      "Each grader run claims capacity independently and reports worker health spans.\n\n## Collection\n\nThe collector waits for all required graders, then advances or schedules repair."
    )
    doc = create_design_doc(markdown: original)
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    create_and_accept = lambda do |current_markdown, selected, proposed|
      start_offset = current_markdown.index(selected)
      expect(start_offset).not_to be_nil

      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: start_offset,
          end_offset: start_offset + selected.length,
          original_markdown: selected,
          proposed_markdown: proposed,
          change_type: "replace"
        }
      }
      expect(response).to have_http_status(:created)
      suggestion_id = parse_body.dig("suggestion", "id")

      sign_in_as(owner)
      post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion_id}/accept"
      expect(response).to have_http_status(:ok)
      sign_in_as(collaborator)
      DesignDocs::AnchorMarkers.strip(doc.reload.markdown)
    end

    after_opening = create_and_accept.call(
      DesignDocs::AnchorMarkers.strip(doc.reload.markdown),
      "# Distributed Parallel Grader Execution\n\nThis design keeps grader execution readable while workers scale out.",
      "# Distributed Parallel Grader Execution\n\nThis design makes grader fanout explicit, bounded, and observable while workers scale out."
    )
    expect(after_opening).to eq(expected_after_opening)

    after_goals = create_and_accept.call(
      DesignDocs::AnchorMarkers.strip(doc.reload.markdown),
      "The workflow should fan out required graders and collect every result.",
      "The workflow fans out required graders, records immutable results, and collects every required verdict."
    )
    expect(after_goals).to eq(expected_after_goals)

    final_markdown = create_and_accept.call(
      DesignDocs::AnchorMarkers.strip(doc.reload.markdown),
      "Each grader run should claim capacity independently.\n\n## Collection\n\nThe collector waits for all required graders before continuing.",
      "Each grader run claims capacity independently and reports worker health spans.\n\n## Collection\n\nThe collector waits for all required graders, then advances or schedules repair."
    )

    expect(final_markdown).to eq(expected_final)
    expect(doc.reload.markdown).to eq(expected_final)
    reviewed_anchor_ids = doc.suggestions.where.not(state: "pending").pluck(:design_doc_anchor_id)
    expect(reviewed_anchor_ids).to match_array(doc.anchors.pluck(:id))
    expect(doc.anchors.pluck(:status).uniq).to eq([ "stale" ])
  end

  it "rejects unsupported suggestion change types in v1" do
    doc = create_design_doc(markdown: "Hello world")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
        suggestion: {
          start_offset: 6,
          end_offset: 11,
          original_markdown: "world",
          proposed_markdown: "",
          change_type: "delete"
        }
      }
    }.not_to change(DesignDocSuggestion, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to include("Change type is not included in the list")
    expect(DesignDocs::AnchorMarkers.strip(doc.reload.markdown)).to eq("Hello world")
  end

  it "returns version history newest first" do
    doc = create_design_doc(markdown: "v1")
    doc.versions.create!(markdown: "v2", version_number: 2, actor_kind: "user", actor_user: owner)
    sign_in_as(owner)

    get "/api/v1/app/design_docs/#{doc.id}/versions"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("versions").map { |version| version.fetch("version_number") }).to eq([ 2, 1 ])
    expect(parse_body.fetch("versions")).to all(satisfy { |version| !version.key?("markdown") })
    expect(parse_body.fetch("pagination")).to include("page" => 1, "per_page" => 25, "total" => 2)
    expect(parse_body.fetch("design_doc")).to include("display_id" => "DOC-#{doc.id}")
  end

  it "preloads version actors when returning version history" do
    doc = create_design_doc(markdown: "v1")
    reviewer = Factories.user(email_address: "reviewer@example.com")
    second_reviewer = Factories.user(email_address: "reviewer2@example.com")
    doc.versions.create!(markdown: "v2", version_number: 2, actor_kind: "user", actor_user: reviewer)
    doc.versions.create!(markdown: "v3", version_number: 3, actor_kind: "user", actor_user: second_reviewer)
    sign_in_as(owner)

    user_selects = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      next if payload[:name].to_s.match?(/\ASCHEMA|TRANSACTION\z/)
      next unless sql.match?(/\bFROM [`"]?users[`"]?/i)

      user_selects << sql
    end

    get "/api/v1/app/design_docs/#{doc.id}/versions"

    ActiveSupport::Notifications.unsubscribe(subscriber)
    subscriber = nil
    expect(response).to have_http_status(:ok)
    expect(user_selects.size).to be <= 3
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if defined?(subscriber) && subscriber
  end

  it "reproduces the DOC-20 sequence: a comment anchor survives until an unrelated full-document suggestion overwrites it, then goes stale" do
    doc = create_design_doc(markdown: "Alpha beta gamma delta")
    doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    sign_in_as(collaborator)

    post "/api/v1/app/design_docs/#{doc.id}/comments", params: {
      comment: { body: "directory's legacy sections", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    }
    expect(response).to have_http_status(:created)
    thread_id = parse_body.dig("thread", "id")
    version_before_rewrite = doc.reload.current_version

    post "/api/v1/app/design_docs/#{doc.id}/suggestions", params: {
      suggestion: {
        start_offset: 0,
        end_offset: DesignDocs::AnchorMarkers.strip(doc.reload.markdown).length,
        original_markdown: DesignDocs::AnchorMarkers.strip(doc.markdown),
        proposed_markdown: "Zeta omega",
        change_type: "replace",
        change_summary: "Full rewrite"
      }
    }
    expect(response).to have_http_status(:created)
    suggestion_id = parse_body.dig("suggestion", "id")

    sign_in_as(owner)
    post "/api/v1/app/design_docs/#{doc.id}/suggestions/#{suggestion_id}/accept"
    expect(response).to have_http_status(:ok)
    current_version_number = parse_body.dig("design_doc", "current_version_number")

    thread = DesignDocThread.find(thread_id)
    expect(thread.anchor.status).to eq("stale")

    # The current-document payload still carries the thread record (so an
    # audit trail / thread count is possible), but its anchor is flagged
    # stale so the SPA's current-version thread rail and editor highlights
    # (which only render "active" anchors) hide it.
    get "/api/v1/app/design_docs/#{doc.id}"
    expect(response).to have_http_status(:ok)
    current_doc_thread = parse_body.dig("design_doc", "threads").find { |json| json.fetch("id") == thread_id }
    expect(current_doc_thread.dig("anchor", "status")).to eq("stale")

    get "/api/v1/app/design_docs/#{doc.id}/versions/#{version_before_rewrite.id}/threads"
    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("version").fetch("version_number")).to eq(version_before_rewrite.version_number)
    historical_thread_ids = parse_body.fetch("threads").map { |json| json.fetch("id") }
    expect(historical_thread_ids).to include(thread_id)
    historical_comment = parse_body.fetch("threads").find { |json| json.fetch("id") == thread_id }
    expect(historical_comment.dig("anchor", "selected_text")).to eq("beta")

    current_version_id = DesignDocVersion.find_by!(design_doc_id: doc.id, version_number: current_version_number).id
    get "/api/v1/app/design_docs/#{doc.id}/versions/#{current_version_id}/threads"
    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("threads").map { |json| json.fetch("id") }).not_to include(thread_id)
  end
end
