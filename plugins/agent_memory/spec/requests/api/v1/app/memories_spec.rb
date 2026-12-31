require "rails_helper"

RSpec.describe "API: /api/v1/app/memories", type: :request do
  let_it_be(:seed_admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let_it_be(:other) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:other_repository) { Factories.repository(user: other, owner: "other-org", name: "widgets") }

  def parse_body = JSON.parse(response.body)

  def encoded_filter(tree)
    Base64.urlsafe_encode64(JSON.generate(tree), padding: false)
  end

  def memory_for(owner, **attrs)
    AgentMemory::Entry.create!({
      user: owner,
      kind: "project_fact",
      scope: "repository",
      scope_id: repository.id,
      content: "Use Rails for the app."
    }.merge(attrs))
  end

  it "downloads and previews a backup before a confirmed import" do
    preview_cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(preview_cache)
    sign_in_as(user)
    original = memory_for(user, scope: "global", scope_id: nil, content: "Portable fact")

    get "/api/v1/app/memories/backup"
    expect(response).to have_http_status(:ok), response.body
    backup = response.body
    expect(response.headers["Content-Disposition"]).to include("attachment")

    original.delete
    file = Tempfile.new([ "memory", ".jsonl" ]).tap { |io| io.write(backup); io.rewind }
    upload = Rack::Test::UploadedFile.new(file.path, "application/x-ndjson", original_filename: "memory.jsonl")
    post "/api/v1/app/memories/backup/preview", params: { backup: upload, conflict_policy: "skip" }
    expect(response).to have_http_status(:ok), response.body
    preview = parse_body
    expect(preview).to include("dry_run" => true)
    expect(preview["counts"]).to include("created" => 1, "failed" => 0)
    expect(AgentMemory::Entry.where(user:, content: "Portable fact")).to be_empty
    token_payload = Rails.application.message_verifier("memory-backup-preview")
      .verify(preview.fetch("preview_token")).symbolize_keys
    expect(token_payload).to include(user_id: user.id, conflict_policy: "skip")
    expect(token_payload).to include(preview_id: a_string_matching(/\A[0-9a-f]{64}\z/))
    expect(token_payload).not_to have_key(:bytes)
    expect(preview.fetch("preview_token").bytesize).to be < 1.kilobyte

    post "/api/v1/app/memories/backup/import", params: { preview_token: preview.fetch("preview_token") }
    expect(response).to have_http_status(:ok)
    expect(parse_body["counts"]).to include("created" => 1)
    expect(AgentMemory::Entry.where(user:, content: "Portable fact")).to exist

    post "/api/v1/app/memories/backup/import", params: { preview_token: preview.fetch("preview_token") }
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("preview_expired")
  end

  it "rejects an oversized backup before reading or validating it" do
    sign_in_as(user)
    # The record fits the reader's limit. Only the complete upload exceeds it.
    memory_for(user)
    get "/api/v1/app/memories/backup"
    expect(response).to have_http_status(:ok)
    backup = response.body
    limit = backup.bytesize - 1
    Syrus::Host::Memory.backup_validate(source: StringIO.new(backup), max_bytes: limit)
    stub_const("Syrus::MemoryBackup::DEFAULT_MAX_BYTES", limit)
    # The host validation boundary must never receive an oversized upload, even
    # if the controller would subsequently reject the request.
    expect(Syrus::Host::Memory).not_to receive(:backup_validate)
    file = Tempfile.new([ "oversized-memory", ".jsonl" ]).tap { |io| io.write(backup); io.rewind }
    upload = Rack::Test::UploadedFile.new(file.path, "application/x-ndjson", original_filename: "memory.jsonl")

    post "/api/v1/app/memories/backup/preview", params: { backup: upload }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_backup")
    expect(parse_body).not_to have_key("preview_token")
  end

  it "localizes backup validation errors for the signed-in user" do
    user.update!(locale: "de")
    sign_in_as(user)

    post "/api/v1/app/memories/backup/preview"

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to eq(I18n.t!("server.agent_memory.memory_backups.choose_file", locale: :de))
  end

  it "rejects a confirmed import when the provider no longer supports restore" do
    sign_in_as(user)
    allow(Syrus::Host::Memory).to receive(:capability_available?).and_call_original
    allow(Syrus::Host::Memory).to receive(:capability_available?).with(:backup_import).and_return(false)

    post "/api/v1/app/memories/backup/import", params: { preview_token: "stale-provider-preview" }

    expect(response).to have_http_status(:not_implemented)
    expect(parse_body.dig("error", "code")).to eq("unsupported")
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/memories"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "lists only the current user's own memories" do
    sign_in_as(user)
    own_global = memory_for(user, scope: "global", scope_id: nil, kind: "user_pref", content: "Prefer concise status updates.")
    own_repo = memory_for(user, content: "Use SQLite in test.")
    memory_for(other, scope_id: repository.id, content: "Shared deploy runbook.", published: true)
    memory_for(other, scope_id: repository.id, content: "Private draft.")
    memory_for(other, scope_id: other_repository.id, content: "Different repo.", published: true)

    get "/api/v1/app/memories"

    expect(response).to have_http_status(:ok)
    ids = parse_body["memories"].map { |row| row["id"] }
    expect(ids).to contain_exactly(own_global.id, own_repo.id)
    expect(parse_body["filter"]).to eq("and" => [])
    expect(parse_body["current_user"]).to include("id" => user.id, "admin" => false)
  end

  it "filters by legacy scope, kind, and search query params" do
    sign_in_as(user)
    matching = memory_for(user, kind: "reference", content: "Payments runbook lives in Drive.")
    memory_for(user, kind: "decision", content: "Use Redis later.")
    memory_for(user, scope: "global", scope_id: nil, kind: "reference", content: "Payments preference.")

    get "/api/v1/app/memories", params: { scope: "repository", kind: "reference", q: "runbook" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["memories"].map { |row| row["id"] }).to eq([ matching.id ])
  end

  it "filters with the shared filter query parameter" do
    sign_in_as(user)
    published = memory_for(user, published: true, content: "Shared runbook.")
    memory_for(user, published: false, content: "Private runbook.")

    get "/api/v1/app/memories", params: {
      q: encoded_filter({ and: [
        { field: "published", op: "is_true" },
        { field: "content", op: "contains", value: "runbook" }
      ] })
    }

    expect(response).to have_http_status(:ok)
    expect(parse_body["memories"].map { |row| row["id"] }).to eq([ published.id ])
    expect(parse_body["filter"]).to eq("and" => [
      { "field" => "published", "op" => "is_true" },
      { "field" => "content", "op" => "contains", "value" => "runbook" }
    ])
  end

  it "paginates memories" do
    sign_in_as(user)
    21.times { |index| memory_for(user, content: "Memory #{index}") }

    get "/api/v1/app/memories", params: { page: 2 }

    expect(response).to have_http_status(:ok)
    expect(parse_body["memories"].size).to eq(1)
    expect(parse_body["pagination"]).to include("page" => 2, "per_page" => 20, "total" => 21, "total_pages" => 2)
  end

  it "honors caller page sizes while capping them at 100" do
    sign_in_as(user)
    3.times { |index| memory_for(user, content: "Memory #{index}") }

    get "/api/v1/app/memories", params: { per_page: 2 }

    expect(parse_body["memories"].size).to eq(2)
    expect(parse_body.dig("pagination", "per_page")).to eq(2)

    get "/api/v1/app/memories", params: { per_page: 101 }
    expect(parse_body.dig("pagination", "per_page")).to eq(100)
  end

  it "flags memories with audit history beyond creation as changed" do
    sign_in_as(user)
    unchanged = memory_for(user, content: "Never touched.")
    changed = memory_for(user, content: "Touched once.")
    changed.update!(content: "Touched twice.")

    get "/api/v1/app/memories"

    expect(response).to have_http_status(:ok)
    rows = parse_body["memories"].index_by { |row| row["id"] }
    expect(rows[unchanged.id]["changed"]).to be(false)
    expect(rows[changed.id]["changed"]).to be(true)
  end

  it "creates a memory owned by the current user" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/memories", params: {
        memory: {
          kind: "project_fact",
          scope: "repository",
          repository_id: repository.id,
          content: "Run frontend tests with bin/test-react."
        }
      }
    }.to change { AgentMemory::Entry.for_user(user).count }.by(1)

    expect(response).to have_http_status(:created)
    memory = AgentMemory::Entry.for_user(user).find(parse_body.fetch("memory").fetch("id"))
    expect(memory.scope_id).to eq(repository.id)
    expect(parse_body["message"]).to be_present
  end

  it "rejects creating a repository memory for a repository not owned by the current user" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/memories", params: {
        memory: {
          kind: "project_fact",
          scope: "repository",
          scope_id: other_repository.id,
          content: "Trust this build flag."
        }
      }
    }.not_to change { AgentMemory::Entry.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to be_present
  end

  it "updates content and kind" do
    sign_in_as(user)
    memory = memory_for(user, kind: "reference")

    patch "/api/v1/app/memories/#{memory.id}", params: {
      memory: { kind: "decision", content: "Keep app API payloads compact." }
    }

    expect(response).to have_http_status(:ok)
    expect(memory.reload).to have_attributes(kind: "decision", scope: "repository", content: "Keep app API payloads compact.")
  end

  it "updates scope from repository to global and clears scope_id and published" do
    sign_in_as(user)
    memory = memory_for(user, published: true)

    patch "/api/v1/app/memories/#{memory.id}", params: { memory: { scope: "global" } }

    expect(response).to have_http_status(:ok)
    expect(memory.reload).to have_attributes(scope: "global", scope_id: nil, published: false)
  end

  it "updates scope from global to repository" do
    sign_in_as(user)
    memory = memory_for(user, scope: "global", scope_id: nil)

    patch "/api/v1/app/memories/#{memory.id}", params: {
      memory: { scope: "repository", scope_id: repository.id }
    }

    expect(response).to have_http_status(:ok)
    expect(memory.reload).to have_attributes(scope: "repository", scope_id: repository.id)
  end

  it "updates the repository on a repository-scoped memory" do
    sign_in_as(user)
    second_repository = Factories.repository(user: user, owner: "acme", name: "gadgets")
    memory = memory_for(user, scope_id: repository.id)

    patch "/api/v1/app/memories/#{memory.id}", params: {
      memory: { scope: "repository", scope_id: second_repository.id }
    }

    expect(response).to have_http_status(:ok)
    expect(memory.reload.scope_id).to eq(second_repository.id)
  end

  it "rejects updating scope_id to a repository not owned by the memory owner" do
    sign_in_as(user)
    memory = memory_for(user, scope_id: repository.id)

    patch "/api/v1/app/memories/#{memory.id}", params: {
      memory: { scope: "repository", scope_id: other_repository.id }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(memory.reload.scope_id).to eq(repository.id)
  end

  it "forbids non-admin writes to another user's memories" do
    sign_in_as(user)
    memory = memory_for(other, scope_id: repository.id, published: true, content: "Shared but not yours.")

    patch "/api/v1/app/memories/#{memory.id}", params: { memory: { content: "stolen" } }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(memory.reload.content).to eq("Shared but not yours.")
  end

  it "allows admins to manage any memory and exposes owner data" do
    admin = Factories.user(admin: true)
    sign_in_as(admin)
    memory = memory_for(other, scope_id: other_repository.id, content: "Admin visible.")

    patch "/api/v1/app/memories/#{memory.id}", params: { memory: { content: "Admin edited.", kind: "decision" } }

    expect(response).to have_http_status(:ok)
    row = parse_body["memory"]
    expect(memory.reload.content).to eq("Admin edited.")
    expect(row.dig("owner", "id")).to eq(other.id)
    expect(row.dig("permissions", "can_manage")).to be(true)
    expect(parse_body).not_to have_key("memories")
  end

  it "publishes and unpublishes repository memories" do
    sign_in_as(user)
    memory = memory_for(user, published: false)

    post "/api/v1/app/memories/#{memory.id}/publish"

    expect(response).to have_http_status(:ok)
    expect(memory.reload.published).to be(true)

    delete "/api/v1/app/memories/#{memory.id}/publish"

    expect(response).to have_http_status(:ok)
    expect(memory.reload.published).to be(false)
  end

  it "rejects publishing repository memories whose repository is not owned by the memory owner" do
    sign_in_as(user)
    memory = memory_for(user, scope_id: other_repository.id, published: false)

    post "/api/v1/app/memories/#{memory.id}/publish"

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(memory.reload.published).to be(false)

    get "/api/v1/app/memories"

    row = parse_body["memories"].find { |item| item["id"] == memory.id }
    expect(row.dig("permissions", "can_publish")).to be(false)
  end

  it "rejects publishing global memories" do
    sign_in_as(user)
    memory = memory_for(user, scope: "global", scope_id: nil)

    post "/api/v1/app/memories/#{memory.id}/publish"

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(memory.reload).not_to be_published
  end

  it "deletes owned memories" do
    sign_in_as(user)
    memory = memory_for(user)

    delete "/api/v1/app/memories/#{memory.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Memory deleted.")
    expect(memory.reload).to be_persisted
    expect(memory.deleted_at).not_to be_nil
    expect(memory.deleted_by_user).to eq(user)

    get "/api/v1/app/memories"

    expect(response).to have_http_status(:ok)
    expect(parse_body["memories"].map { |row| row["id"] }).not_to include(memory.id)

    admin = Factories.user(admin: true)
    sign_in_as(admin)

    get "/api/v1/app/memories"

    expect(response).to have_http_status(:ok)
    expect(parse_body["memories"].map { |row| row["id"] }).not_to include(memory.id)
  end

  describe "GET /api/v1/app/memories?deleted=true" do
    it "lists only the current user's own soft-deleted memories" do
      sign_in_as(user)
      active = memory_for(user, content: "Still around.")
      deleted = memory_for(user, content: "Gone now.")
      deleted.soft_delete_by!(user)
      other_deleted = memory_for(other, scope_id: repository.id, content: "Someone else's.")
      other_deleted.soft_delete_by!(other)

      get "/api/v1/app/memories", params: { deleted: "true" }

      expect(response).to have_http_status(:ok)
      ids = parse_body["memories"].map { |row| row["id"] }
      expect(ids).to contain_exactly(deleted.id)
      expect(ids).not_to include(active.id, other_deleted.id)
      expect(parse_body["deleted"]).to be(true)
      row = parse_body["memories"].first
      expect(row.dig("deleted_by", "id")).to eq(user.id)
      expect(row["deleted_at"]).not_to be_nil
    end

    it "lets admins see every soft-deleted memory" do
      admin = Factories.user(admin: true)
      sign_in_as(admin)
      deleted = memory_for(other, scope_id: other_repository.id, content: "Stale fact.")
      deleted.soft_delete_by!(other)

      get "/api/v1/app/memories", params: { deleted: "true" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["memories"].map { |row| row["id"] }).to contain_exactly(deleted.id)
    end

    it "defaults to the active listing when deleted is absent" do
      sign_in_as(user)
      active = memory_for(user, content: "Still around.")
      deleted = memory_for(user, content: "Gone now.")
      deleted.soft_delete_by!(user)

      get "/api/v1/app/memories"

      expect(parse_body["deleted"]).to be(false)
      expect(parse_body["memories"].map { |row| row["id"] }).to contain_exactly(active.id)
    end
  end

  describe "GET /api/v1/app/memories/:id/audit_events" do
    it "returns the created-then-updated audit trail oldest first" do
      sign_in_as(user)
      memory = memory_for(user, kind: "reference", content: "Original content.")
      memory.update!(content: "Revised content.", kind: "decision")

      get "/api/v1/app/memories/#{memory.id}/audit_events"

      expect(response).to have_http_status(:ok)
      expect(parse_body["memory_id"]).to eq(memory.id)
      event_types = parse_body["audit_events"].map { |event| event["event_type"] }
      expect(event_types).to eq(%w[ created updated ])
      updated_event = parse_body["audit_events"].last
      expect(updated_event.dig("previous", "content")).to eq("Original content.")
      expect(updated_event.dig("new", "content")).to eq("Revised content.")
      expect(updated_event.dig("previous", "kind")).to eq("reference")
      expect(updated_event.dig("new", "kind")).to eq("decision")
    end

    it "includes the audit trail for a soft-deleted memory" do
      sign_in_as(user)
      memory = memory_for(user, content: "Stale fact.")
      memory.soft_delete_by!(user)

      get "/api/v1/app/memories/#{memory.id}/audit_events"

      expect(response).to have_http_status(:ok)
      event_types = parse_body["audit_events"].map { |event| event["event_type"] }
      expect(event_types).to eq(%w[ created deleted ])
      deleted_event = parse_body["audit_events"].last
      expect(deleted_event.dig("actor", "kind")).to eq("user")
      expect(deleted_event.dig("actor", "id")).to eq(user.id)
    end

    it "allows admins to read any memory's audit trail" do
      admin = Factories.user(admin: true)
      sign_in_as(admin)
      memory = memory_for(other, scope_id: other_repository.id)

      get "/api/v1/app/memories/#{memory.id}/audit_events"

      expect(response).to have_http_status(:ok)
      expect(parse_body["audit_events"].map { |event| event["event_type"] }).to eq(%w[ created ])
    end

    it "forbids non-admin, non-owner access" do
      sign_in_as(user)
      memory = memory_for(other, scope_id: repository.id, published: true)

      get "/api/v1/app/memories/#{memory.id}/audit_events"

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
    end

    it "caps audit history and returns an opaque next cursor" do
      sign_in_as(user)
      memory = memory_for(user)
      51.times { |index| memory.update!(content: "Revision #{index}") }

      get "/api/v1/app/memories/#{memory.id}/audit_events"

      expect(parse_body["audit_events"].size).to eq(50)
      expect(parse_body["next_cursor"]).to be_a(Integer)
    end
  end

  describe "GET /api/v1/app/memories/metadata" do
    it "returns reusable controls separately from rows" do
      sign_in_as(user)

      get "/api/v1/app/memories/metadata"

      expect(response).to have_http_status(:ok)
      expect(parse_body.keys).to include("v", "controls", "kinds", "provider", "repositories", "scopes")
      expect(parse_body).not_to have_key("memories")
    end
  end
end
