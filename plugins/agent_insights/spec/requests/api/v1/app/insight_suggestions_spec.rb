require "rails_helper"

RSpec.describe "App API insight suggestions", type: :request do
  let!(:seed_admin) { Factories.user(admin: true) }
  let(:user)       { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job)        { Factories.job_with_run(user: user, repository: repository, kind: "agent_insight", issue_number: nil) }

  def parse_body
    JSON.parse(response.body)
  end

  def create_suggestion(**attrs)
    AgentInsights::Suggestion.create!({
      job:        job,
      repository: repository,
      title:      "Repeated prepare failures",
      category:   "repeated_failure",
      severity:   "high",
      confidence: 0.85
    }.merge(attrs))
  end

  def enable_feature
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
  end

  def disable_feature
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: false, disableable: true)
  end

  describe "feature flag off" do
    before { disable_feature }

    # Authentication runs before the plugin-disabled check, so an anonymous
    # request to a disabled plugin's route is a 401 rather than a 404. That is
    # the host dispatcher's ordering, not this plugin's business.
    it "still requires authentication when the plugin is disabled" do
      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"
      expect(response).to have_http_status(:unauthorized)
    end

    it "returns 404 for the list endpoint when authenticated" do
      sign_in_as(user)
      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
    end

    it "returns 404 for the update endpoint" do
      enable_feature
      suggestion = create_suggestion
      disable_feature
      sign_in_as(user)

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}", params: { action_type: "dismiss" }, as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "unauthenticated" do
    before { enable_feature }

    it "returns 401 for the list endpoint" do
      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"
      expect(response).to have_http_status(:unauthorized)
    end

    it "returns 401 for the update endpoint" do
      suggestion = create_suggestion
      patch "/api/v1/app/insight_suggestions/#{suggestion.id}", params: { action_type: "dismiss" }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "GET /api/v1/app/repositories/:repository_id/insight_suggestions" do
    describe "SmartFolder/FilterBar conformance" do
      let!(:contract_pending) { create_suggestion(title: "Pending") }
      let!(:contract_accepted) { create_suggestion(title: "Accepted").tap(&:accept!) }
      let(:smart_folder_contract_subject) { AgentInsights::SmartFolders::SUBJECT }
      let(:smart_folder_contract_folder) do
        SmartFolder.ensure_builtins_for_subject!(smart_folder_contract_subject)
        SmartFolder.builtins(smart_folder_contract_subject).find_by!(name: "Pending")
      end
      let(:smart_folder_contract_seed_filter) { Filters::SmartFolderResolution.preset_tree("agent_insights_pending") }
      let(:smart_folder_contract_seed_ids) { [ contract_pending.id ] }
      let(:smart_folder_contract_replacement_filter) { { "and" => [ { "field" => "state", "op" => "is", "value" => "accepted" } ] } }
      let(:smart_folder_contract_replacement_ids) { [ contract_accepted.id ] }
      let(:smart_folder_contract_unfiltered_ids) { [ contract_pending.id, contract_accepted.id ] }
      let(:smart_folder_contract_request) { ->(params) { get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: params } }
      let(:smart_folder_contract_body) { parse_body }
      let(:smart_folder_contract_result_ids) { smart_folder_contract_body.fetch("suggestions").map { |row| row.fetch("id") } }

      before do
        enable_feature
        sign_in_as(user)
      end

      include_examples "a SmartFolder-backed FilterBar endpoint", contract_surface: :repository
    end

    before do
      enable_feature
      sign_in_as(user)
    end

    it "returns 404 for a repository not belonging to the user" do
      other_repo = Factories.repository(user: Factories.user)

      get "/api/v1/app/repositories/#{other_repo.id}/insight_suggestions"

      expect(response).to have_http_status(:not_found)
    end

    it "allows a RepositoryMembership collaborator to view insight suggestions" do
      collaborator = Factories.user(email_address: "collaborator@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "read")
      sign_in_as(collaborator)

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("repository", "can_write")).to be false
    end

    it "returns 404 for a user who is neither the owner nor a member" do
      unrelated_user = Factories.user(email_address: "unrelated@example.com")
      sign_in_as(unrelated_user)

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      expect(response).to have_http_status(:not_found)
    end

    it "returns an empty suggestions list when none exist" do
      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["suggestions"]).to eq([])
      expect(body.dig("repository", "id")).to eq(repository.id)
      expect(body["meta"]).to include("total" => 0, "page" => 1, "per_page" => 20, "total_pages" => 1)
    end

    it "does not embed the repository tab catalog" do
      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      expect(response).to have_http_status(:ok)
      expect(parse_body).not_to have_key("tabs")
    end

    it "returns suggestions ordered by severity then confidence" do
      s_low    = create_suggestion(severity: "low",    confidence: 0.9, title: "Low")
      s_medium = create_suggestion(severity: "medium", confidence: 0.5, title: "Medium")
      s_high   = create_suggestion(severity: "high",   confidence: 0.8, title: "High")

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      expect(response).to have_http_status(:ok)
      ids = parse_body["suggestions"].map { |s| s["id"] }
      expect(ids).to eq([ s_high.id, s_medium.id, s_low.id ])
    end

    it "returns meta with total, page, per_page, and total_pages" do
      3.times { create_suggestion }

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      body = parse_body
      expect(body["meta"]).to include(
        "total"       => 3,
        "page"        => 1,
        "per_page"    => 20,
        "total_pages" => 1
      )
    end

    it "returns smart folders, filter schema, and defaults to the pending folder" do
      pending = create_suggestion(title: "Pending")
      accepted = create_suggestion(title: "Accepted")
      accepted.accept!

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to eq([ pending.id ])
      expect(body["active_smart_folder_id"]).to be_present
      expect(body["smart_folders"].map { |folder| folder["i18n_key"] }).to include(
        "agent_insights_pending",
        "agent_insights_accepted",
        "agent_insights_dismissed",
        "agent_insights_retired",
        "agent_insights_all"
      )
      expect(body["smart_folders"].map { |folder| folder["path"] }).to all(start_with("/agent_insights"))
      expect(body["filter_schema"].map { |field| field["field"] }).to include(
        "created_at",
        "state",
        "severity",
        "proposal_type",
        "category",
        "confidence",
        "created_job_present"
      )
    end

    it "filters suggestions by state and returns unfiltered state counts" do
      create_suggestion(title: "Pending")
      accepted = create_suggestion(title: "Accepted")
      dismissed = create_suggestion(title: "Dismissed")
      accepted.accept!
      dismissed.dismiss!

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { state: "accepted" }

      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to eq([ accepted.id ])
      expect(body["meta"]).to include("total" => 1, "state" => "accepted")
      expect(body.dig("meta", "counts")).to include(
        "pending"   => 1,
        "accepted"  => 1,
        "dismissed" => 1,
        "all"       => 3
      )
    end

    it "filters suggestions by created_at range and keeps state counts within the remaining filters" do
      old_pending = create_suggestion(title: "Old pending")
      old_pending.update_column(:created_at, Time.zone.parse("2026-01-10T12:00:00Z"))
      recent_pending = create_suggestion(title: "Recent pending")
      recent_pending.update_column(:created_at, Time.zone.parse("2026-02-10T12:00:00Z"))
      old_accepted = create_suggestion(title: "Old accepted")
      old_accepted.accept!
      old_accepted.update_column(:created_at, Time.zone.parse("2026-01-11T12:00:00Z"))

      q = Filters::QueryParam.encode(
        "and" => [
          { "field" => "created_at", "op" => "between", "value" => [ "2026-01-01T00:00:00Z", "2026-01-31T23:59:59Z" ] }
        ]
      )

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { q: q, state: "all" }

      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to match_array([ old_pending.id, old_accepted.id ])
      expect(body.dig("meta", "counts")).to include(
        "pending"  => 1,
        "accepted" => 1,
        "all"      => 2
      )
      expect(body["suggestions"].map { |s| s["id"] }).not_to include(recent_pending.id)
    end

    # FilterBar seeds its draft chip list from the server's already-merged
    # `filter`, so adding a chip via the chip bar resends the SmartFolder's
    # own chip alongside it -- q is never "just the new chip" once a
    # SmartFolder is active. See AgentInsights::Filter and
    # Filters::BaseFilter.smart_folder_floor.
    it "adds a chip via the FilterBar without duplicating the active SmartFolder's own chip" do
      high_pending = create_suggestion(title: "High pending", severity: "high")
      create_suggestion(title: "Low pending", severity: "low")
      accepted = create_suggestion(title: "High accepted", severity: "high")
      accepted.accept!
      SmartFolder.ensure_builtins_for_subject!(AgentInsights::SmartFolders::SUBJECT)
      pending_folder = SmartFolder.builtins(AgentInsights::SmartFolders::SUBJECT).find_by!(name: "Pending")
      q = Filters::QueryParam.encode(
        "and" => [
          { "field" => "state", "op" => "is", "value" => "pending" },
          { "field" => "severity", "op" => "is", "value" => "high" }
        ]
      )

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions",
          params: { smart_folder_id: pending_folder.id, q: q }

      body = parse_body
      expect(body["filter"]).to eq(
        "and" => [
          { "field" => "state", "op" => "is", "value" => "pending" },
          { "field" => "severity", "op" => "is", "value" => "high" }
        ]
      )
      expect(body["suggestions"].map { |s| s["id"] }).to eq([ high_pending.id ])
      expect(body["suggestions"].map { |s| s["id"] }).not_to include(accepted.id)
    end

    it "excludes retired suggestions from the pending state filter and includes them in retired/all" do
      pending_suggestion = create_suggestion(title: "Pending")
      retired = create_suggestion(title: "Stale")
      retired.retire!(reason: "Duplicate finding.", actor: nil)

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { state: "pending" }
      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to eq([ pending_suggestion.id ])
      expect(body.dig("meta", "counts")).to include("pending" => 1, "retired" => 1, "all" => 2)

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { state: "retired" }
      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to eq([ retired.id ])

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { state: "all" }
      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to match_array([ pending_suggestion.id, retired.id ])
    end

    it "returns retirement fields for a retired suggestion" do
      superseding = create_suggestion(title: "Newer finding")
      retired = create_suggestion(title: "Stale finding")
      retired.retire!(reason: "Folded into the newer finding.", actor: nil, superseded_by_insight: superseding)

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { state: "retired" }

      suggestion = parse_body["suggestions"].first
      expect(suggestion["state"]).to eq("retired")
      expect(suggestion).not_to have_key("retired_reason")
      expect(suggestion["superseded_by_insight_id"]).to eq(superseding.id)
    end

    it "does not mutate stale remove_memory suggestions while listing" do
      memory = ::AgentMemory::Entry.create!(
        user: user,
        kind: "project_fact",
        scope: "repository",
        scope_id: repository.id,
        content: "Old memory."
      )
      suggestion = create_suggestion(
        proposal_type: "remove_memory",
        target_memory: memory,
        stale_memory_text: memory.content,
        stale_memory_evidence: "The memory is obsolete."
      )
      memory.soft_delete_by!(user)

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { state: "pending" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["suggestions"].map { |s| s["id"] }).to include(suggestion.id)
      expect(body.dig("meta", "counts")).to include(
        "pending"  => 1,
        "accepted" => 0,
        "all"      => 1
      )
      expect(suggestion.reload.pending?).to be true
    end

    it "paginates suggestions and returns the correct subset on page 2" do
      suggestions = 25.times.map { |i| create_suggestion(title: "Suggestion #{i}", confidence: (25 - i).to_f / 25) }

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions", params: { page: 2, per_page: 20 }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["suggestions"].length).to eq(5)
      expect(body["meta"]).to include(
        "total"       => 25,
        "page"        => 2,
        "per_page"    => 20,
        "total_pages" => 2
      )
    end

    it "paginates within the requested state and returns counts for every tab" do
      3.times { |i| create_suggestion(title: "Pending #{i}") }
      2.times do |i|
        suggestion = create_suggestion(title: "Dismissed #{i}")
        suggestion.dismiss!
      end
      25.times do |i|
        suggestion = create_suggestion(title: "Accepted #{i}", confidence: (25 - i).to_f / 25)
        suggestion.accept!
      end

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions",
          params: { state: "accepted", page: 2, per_page: 20 }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["suggestions"].length).to eq(5)
      expect(body["suggestions"].pluck("state").uniq).to eq([ "accepted" ])
      expect(body.dig("meta", "counts")).to include(
        "pending"   => 3,
        "accepted"  => 25,
        "dismissed" => 2,
        "all"       => 30
      )
      expect(body["meta"]).to include(
        "total"       => 25,
        "page"        => 2,
        "per_page"    => 20,
        "total_pages" => 2
      )
    end

    it "returns the expected fields for each suggestion" do
      create_suggestion(
        title:             "Cache misses",
        category:          "inefficiency",
        severity:          "medium",
        confidence:        0.75,
        suggested_prompt:  "Fix the caching",
        memory_suggestion: "Always warm the cache"
      )

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      suggestion = parse_body["suggestions"].first
      expect(suggestion["slug"]).to match(/\AINSIGHT-\d+\z/)
      expect(suggestion["title"]).to eq("Cache misses")
      expect(suggestion["category"]).to eq("inefficiency")
      expect(suggestion["severity"]).to eq("medium")
      expect(suggestion["confidence"]).to be_within(0.01).of(0.75)
      expect(suggestion["state"]).to eq("pending")
      expect(suggestion["proposal_type"]).to eq("create_job")
      expect(suggestion["has_memory_suggestion"]).to be true
      expect(suggestion["has_suggested_prompt"]).to be true
      expect(suggestion).not_to have_key("suggested_prompt")
    end

    it "resolves insight slugs through the global slug ref endpoint" do
      suggestion = create_suggestion(title: "Cache misses", suggested_prompt: "Fix the caching")

      get "/api/v1/app/slug_refs/INSIGHT-#{suggestion.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("slug_ref")).to include(
        "canonical_slug" => "INSIGHT-#{suggestion.id}",
        "type" => "insight",
        "prefix" => "INSIGHT",
        "display_label" => "Insight",
        "numeric_id" => suggestion.id,
        "accessible" => true,
        "web_path" => "/repositories/#{repository.id}/plugin/insights?state=all&page=1#INSIGHT-#{suggestion.id}",
        "api_preview_path" => "/api/v1/app/insight_suggestions/#{suggestion.id}/preview",
        "copyable" => true,
        "preview_available" => true,
        "linkifies_generated_text" => true
      )
    end

    it "resolves saved insight links with bounded queries across pages" do
      # A cold provider timing out only at bootstrap invalidates the scope
      # before we can measure the queries used to resolve saved links.
      stub_const("Navigation::Catalog::METADATA_BUDGET", 30.0)
      stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
      stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
      suggestions = Array.new(21) { create_suggestion }
      ids = suggestions.values_at(0, 3, 7, 20).map { |record| "slug:INSIGHT:#{record.id}" }
      get "/api/v1/app/bootstrap"
      scope = parse_body.fetch("go_to").fetch("scope")
      queries_for = lambda do |batch|
        queries = []
        capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].include?("agent_insight_suggestions") }
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
          post "/api/v1/app/navigation/resolve", params: { scope:, ids: batch }, as: :json
        end
        expect(response).to have_http_status(:ok)
        expect(parse_body.fetch("targets").pluck("id")).to eq(batch)
        queries.size
      end

      single = queries_for.call(ids.take(1))
      expect(queries_for.call(ids)).to be <= single + 1
      expect(parse_body.fetch("targets").pluck("url")).to eq(
        suggestions.values_at(0, 3, 7, 20).map do |record|
          "/s/INSIGHT-#{record.id}"
        end
      )
    end

    it "redirects global insight slugs to the focused repository insights page" do
      suggestion = create_suggestion

      get "/s/INSIGHT-#{suggestion.id}"

      expect(response).to redirect_to("/repositories/#{repository.id}/plugin/insights?state=all&page=1#INSIGHT-#{suggestion.id}")
    end

    it "redirects global insight slugs to the page containing the suggestion" do
      20.times do |index|
        create_suggestion(title: "Earlier #{index}", severity: "high", confidence: 1.0 - (index * 0.01))
      end
      target = create_suggestion(title: "Later", severity: "low", confidence: 1.0)

      get "/s/INSIGHT-#{target.id}"

      expect(response).to redirect_to("/repositories/#{repository.id}/plugin/insights?state=all&page=2#INSIGHT-#{target.id}")
    end

    it "returns a lightweight preview payload for accessible insights" do
      created_job = Factories.job_with_run(user: user, repository: repository, issue_title: "Fix cache")
      suggestion = create_suggestion(
        title: "Cache misses",
        category: "inefficiency",
        severity: "medium",
        confidence: 0.75,
        suggested_prompt: "Fix the caching",
        created_job: created_job
      )

      get "/api/v1/app/insight_suggestions/#{suggestion.id}/preview"

      expect(response).to have_http_status(:ok)
      insight = parse_body.fetch("insight")
      expect(insight).to include(
        "id" => suggestion.id,
        "display_id" => "INSIGHT-#{suggestion.id}",
        "accessible" => true,
        "title" => "Cache misses",
        "summary" => "Fix the caching",
        "category" => "inefficiency",
        "severity" => "medium",
        "confidence" => 0.75,
        "state" => "pending",
        "proposal_type" => "create_job",
        "web_path" => "/repositories/#{repository.id}/plugin/insights?state=all&page=1#INSIGHT-#{suggestion.id}"
      )
      expect(insight.fetch("repository")).to include("slug" => repository.slug, "insights_path" => "/repositories/#{repository.id}/plugin/insights")
      expect(insight.fetch("created_job")).to include("slug" => created_job.slug, "title" => "Fix cache")
    end

    it "allows a repository collaborator to preview an insight" do
      collaborator = Factories.user(email_address: "insight-preview@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "read")
      suggestion = create_suggestion(title: "Shared cache misses")
      sign_in_as(collaborator)

      get "/api/v1/app/insight_suggestions/#{suggestion.id}/preview"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("insight")).to include(
        "id" => suggestion.id,
        "accessible" => true,
        "title" => "Shared cache misses"
      )
    end

    it "returns neutral inaccessible slug and preview payloads for hidden repository insights" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job = Factories.job_with_run(user: other_user, repository: other_repo, kind: "agent_insight", issue_number: nil)
      hidden = AgentInsights::Suggestion.create!(
        job: other_job,
        repository: other_repo,
        title: "Hidden cache misses",
        category: "private",
        severity: "high",
        confidence: 0.9,
        suggested_prompt: "Secret fix"
      )

      get "/api/v1/app/slug_refs/INSIGHT-#{hidden.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("slug_ref")).to include(
        "canonical_slug" => "INSIGHT-#{hidden.id}",
        "type" => "insight",
        "accessible" => false,
        "web_path" => nil,
        "api_preview_path" => nil
      )
      expect(response.body).not_to include("Hidden cache misses")
      expect(response.body).not_to include("Secret fix")

      get "/api/v1/app/insight_suggestions/#{hidden.id}/preview"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("insight")).to eq(
        "display_id" => "INSIGHT-#{hidden.id}",
        "accessible" => false
      )
      expect(response.body).not_to include("Hidden cache misses")
      expect(response.body).not_to include("Secret fix")
    end

    it "redacts GitHub credentials from suggestion copy before rendering" do
      create_suggestion(
        title: "Leak https://x-access-token:ghs_titlesecret@github.com/acme/widgets.git",
        category: "leak https://x-access-token:ghs_categorysecret@github.com/acme/widgets.git",
        suggested_prompt: "Fix git clone https://x-access-token:ghs_promptsecret@github.com/acme/widgets.git",
        memory_suggestion: "Avoid git ls-remote https://x-access-token:github_pat_memorysecret@github.com/acme/widgets.git"
      )

      get "/api/v1/app/repositories/#{repository.id}/insight_suggestions"

      text = response.body
      expect(text).to include("https://x-access-token:[REDACTED]@github.com/acme/widgets.git")
      expect(text).not_to include("ghs_titlesecret")
      expect(text).not_to include("ghs_categorysecret")
      expect(text).not_to include("ghs_promptsecret")
      expect(text).not_to include("github_pat_memorysecret")
      expect(text).not_to include("x-access-token:ghs_")
      expect(text).not_to include("x-access-token:github_pat_")
    end
  end

  describe "GET /api/v1/app/insight_suggestions/:id" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "loads long suggestion details separately from list rows" do
      suggestion = create_suggestion(
        suggested_prompt: "Fix the caching",
        memory_suggestion: "Always warm the cache",
        evidence: [ { "job_id" => job.id, "kind" => "failure" } ]
      )

      get "/api/v1/app/insight_suggestions/#{suggestion.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("suggestion")).to include(
        "suggested_prompt" => "Fix the caching",
        "memory_suggestion" => "Always warm the cache",
        "evidence" => [ a_hash_including("job_id" => job.id, "kind" => "failure") ]
      )
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — dismiss" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "marks the suggestion dismissed" do
      suggestion = create_suggestion

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "dismiss" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["suggestion"]["state"]).to eq("dismissed")
      expect(suggestion.reload.dismissed?).to be true
    end

    it "allows a write-tier repository collaborator to dismiss a suggestion" do
      collaborator = Factories.user(email_address: "insight-dismiss-writer@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "write")
      suggestion = create_suggestion
      sign_in_as(collaborator)

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "dismiss" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(suggestion.reload).to be_dismissed
    end

    it "rejects a read-only repository collaborator" do
      collaborator = Factories.user(email_address: "insight-dismiss-reader@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "read")
      suggestion = create_suggestion
      sign_in_as(collaborator)

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "dismiss" }, as: :json

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
      expect(suggestion.reload).to be_pending
    end

    it "returns 422 when the suggestion is already accepted" do
      suggestion = create_suggestion
      suggestion.accept!

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "dismiss" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns 404 for a suggestion belonging to another user" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job  = Factories.job_with_run(user: other_user, repository: other_repo, kind: "agent_insight", issue_number: nil)
      other_suggestion = AgentInsights::Suggestion.create!(
        job: other_job, repository: other_repo,
        title: "Other", category: "c", severity: "low", confidence: 0.5
      )

      patch "/api/v1/app/insight_suggestions/#{other_suggestion.id}",
            params: { action_type: "dismiss" }, as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — accept" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "marks the suggestion accepted without creating a job" do
      suggestion = create_suggestion

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "accept", create_job: false }, as: :json

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["suggestion"]["state"]).to eq("accepted")
      expect(body["job"]).to be_nil
      expect(suggestion.reload.accepted?).to be true
    end

    it "allows a write-tier repository collaborator to accept a suggestion" do
      collaborator = Factories.user(email_address: "insight-accept@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "write")
      suggestion = create_suggestion
      sign_in_as(collaborator)

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "accept", create_job: false }, as: :json

      expect(response).to have_http_status(:ok)
      expect(suggestion.reload).to be_accepted
    end

    it "creates a direct job and marks the suggestion accepted when create_job is true" do
      suggestion = create_suggestion(suggested_prompt: "Fix the thing")

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "accept", create_job: true, prompt: "Fix the thing" }, as: :json
      }.to change(Job, :count).by(1)

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["suggestion"]["state"]).to eq("accepted")
      expect(body["job"]).not_to be_nil
      expect(body.dig("job", "state")).to be_present
      created_job = suggestion.reload.created_job
      expect(created_job).to be_present
      expect(created_job).to be_queued
      expect(created_job).to have_attributes(
        kind: "direct",
        job_provider_setting: "default"
      )
      expect(created_job.workflows.where(trigger_kind: "initial")).to exist
    end

    it "creates only one job when accepting the same suggestion twice" do
      suggestion = create_suggestion(suggested_prompt: "Fix the thing")
      accept_params = { action_type: "accept", create_job: true, prompt: "Fix the thing" }

      expect {
        2.times do
          patch "/api/v1/app/insight_suggestions/#{suggestion.id}", params: accept_params, as: :json
        end
      }.to change(Job, :count).by(1)

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.created_job).to be_present
    end

    it "does not create a job when the suggestion was dismissed" do
      suggestion = create_suggestion(suggested_prompt: "Fix the thing")
      suggestion.dismiss!

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "accept", create_job: true, prompt: "Fix the thing" }, as: :json
      }.not_to change(Job, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.created_job).to be_nil
    end

    it "preserves an explicit agent provider the same way direct job creation does" do
      user.update!(codex_api_key: "ck-test")
      suggestion = create_suggestion(suggested_prompt: "Fix the thing")

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "accept", create_job: true, prompt: "Fix the thing", agent_provider: "codex" }, as: :json

      expect(response).to have_http_status(:ok)
      created_job = suggestion.reload.created_job
      expect(created_job).to have_attributes(
        agent_provider: "codex",
        job_provider_setting: "codex"
      )
      expect(created_job.workflow_agent_provider).to eq("codex")
    end

    it "returns 422 when create_job is true but prompt is blank" do
      suggestion = create_suggestion

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "accept", create_job: true, prompt: "" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.pending?).to be true
    end

    it "returns 422 when already dismissed" do
      suggestion = create_suggestion
      suggestion.dismiss!

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "accept" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    def create_removal_suggestion
      memory = ::AgentMemory::Entry.create!(
        user: user,
        kind: "project_fact",
        scope: "repository",
        scope_id: repository.id,
        content: "Old bug still exists."
      )
      create_suggestion(
        proposal_type: "remove_memory",
        target_memory: memory,
        stale_memory_text: memory.content,
        stale_memory_evidence: "Current specs cover the fixed path."
      )
    end

    it "tells the user whether acceptance removed the memory or it was already gone" do
      active = create_removal_suggestion
      obsolete = create_removal_suggestion
      obsolete.target_memory.soft_delete_by!(user)

      patch "/api/v1/app/insight_suggestions/#{active.id}", params: { action_type: "accept" }, as: :json
      expect(parse_body.fetch("message")).to eq("Memory removed and suggestion accepted.")

      patch "/api/v1/app/insight_suggestions/#{obsolete.id}", params: { action_type: "accept" }, as: :json
      expect(parse_body.fetch("message")).to eq("Memory was already removed and suggestion accepted.")
    end

    it "soft-deletes the target memory when accepting a remove_memory suggestion" do
      suggestion = create_removal_suggestion
      memory = suggestion.target_memory

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "accept" }, as: :json
      }.to change(::AgentMemory::AuditEvent.where(entry: memory, event_type: "deleted"), :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to be_present
      expect(parse_body["suggestion"]["state"]).to eq("accepted")
      expect(parse_body["memory_id"]).to eq(memory.id)
      expect(memory.reload.deleted_at).to be_present
      expect(memory.deleted_by_user).to eq(user)
    end

    it "accepts a remove_memory suggestion when the target memory was already deleted" do
      suggestion = create_removal_suggestion
      memory = suggestion.target_memory
      memory.soft_delete_by!(user)

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "accept" }, as: :json
      }.not_to change(::AgentMemory::AuditEvent.where(entry: memory, event_type: "deleted"), :count)

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to be_present
      expect(parse_body["suggestion"]["state"]).to eq("accepted")
      expect(parse_body["memory_id"]).to eq(memory.id)
      expect(suggestion.reload.accepted?).to be true
    end

    it "rejects remove_memory acceptance for a memory the user cannot delete" do
      other_user = Factories.user
      memory = ::AgentMemory::Entry.create!(
        user: other_user,
        kind: "project_fact",
        scope: "repository",
        scope_id: repository.id,
        content: "Published stale memory.",
        published: true
      )
      suggestion = create_suggestion(
        proposal_type: "remove_memory",
        target_memory: memory,
        stale_memory_evidence: "Wrong."
      )

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "accept" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(memory.reload.deleted_at).to be_nil
      expect(suggestion.reload.pending?).to be true
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — save_memory" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "creates a repository-scoped memory from the memory_suggestion" do
      suggestion = create_suggestion(memory_suggestion: "Always check the logs first")

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "save_memory" }, as: :json
      }.to change(::AgentMemory::Entry, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to be_present

      memory = ::AgentMemory::Entry.last
      expect(memory.kind).to eq("project_fact")
      expect(memory.scope).to eq("repository")
      expect(memory.scope_id).to eq(repository.id)
      expect(memory.source_type).to eq("insight")
      expect(memory.source_id).to eq(suggestion.id)
      expect(memory.content).to eq("Always check the logs first")
      expect(parse_body["suggestion"]["state"]).to eq("accepted")
      expect(suggestion.reload.accepted?).to be true
      expect(suggestion.accepted_at).to be_present
    end

    it "allows a write-tier repository collaborator to save the suggested memory" do
      collaborator = Factories.user(email_address: "insight-memory@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "write")
      suggestion = create_suggestion(memory_suggestion: "Keep shared context current")
      sign_in_as(collaborator)

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "save_memory" }, as: :json
      }.to change(::AgentMemory::Entry.where(user: collaborator), :count).by(1)

      expect(response).to have_http_status(:ok)
    end

    it "redacts GitHub credentials before saving a memory from a suggestion" do
      suggestion = create_suggestion(
        memory_suggestion: "Avoid copying https://x-access-token:ghs_memorysecret@github.com/acme/widgets.git"
      )

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "save_memory" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(::AgentMemory::Entry.last.content).to eq(
        "Avoid copying https://x-access-token:[REDACTED]@github.com/acme/widgets.git"
      )
    end

    it "returns 422 when the suggestion has no memory_suggestion" do
      suggestion = create_suggestion(memory_suggestion: nil)

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "save_memory" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — undismiss" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "transitions a dismissed suggestion back to pending" do
      suggestion = create_suggestion
      suggestion.dismiss!

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "undismiss" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["suggestion"]["state"]).to eq("pending")
      expect(parse_body["message"]).to be_present
      expect(suggestion.reload.pending?).to be true
      expect(suggestion.reload.dismissed_at).to be_nil
    end

    it "allows a write-tier team collaborator to restore a dismissed suggestion" do
      collaborator = Factories.user(email_address: "insight-team@example.com")
      team = Team.create!(name: "Insight collaborators")
      team.team_memberships.create!(user: collaborator, role: "member")
      team.team_repositories.create!(repository: repository, role: "write")
      suggestion = create_suggestion
      suggestion.dismiss!
      sign_in_as(collaborator)

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "undismiss" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(suggestion.reload).to be_pending
    end

    it "returns 422 when the suggestion is not dismissed (pending)" do
      suggestion = create_suggestion

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "undismiss" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.pending?).to be true
    end

    it "returns 422 when the suggestion is accepted" do
      suggestion = create_suggestion
      suggestion.accept!

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "undismiss" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.accepted?).to be true
    end

    it "returns 404 for a suggestion belonging to another user" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job  = Factories.job_with_run(user: other_user, repository: other_repo, kind: "agent_insight", issue_number: nil)
      other_suggestion = AgentInsights::Suggestion.create!(
        job: other_job, repository: other_repo,
        title: "Other", category: "c", severity: "low", confidence: 0.5
      )
      other_suggestion.dismiss!

      patch "/api/v1/app/insight_suggestions/#{other_suggestion.id}",
            params: { action_type: "undismiss" }, as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — accept with save_memory when no longer pending" do
    before do
      enable_feature
      sign_in_as(user)
    end

    # Regression: SaveMemory created the memory, then tried to accept the
    # suggestion, and raised ActiveRecord::Rollback when that failed -- outside
    # any transaction. A second accept (double click, another tab) or an
    # accept of a dismissed suggestion left a memory behind and answered 500.
    it "refuses without saving a memory when the suggestion was dismissed" do
      suggestion = create_suggestion(memory_suggestion: "Always warm the cache")
      suggestion.dismiss!

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "accept", save_memory: true }, as: :json
      }.not_to change(::AgentMemory::Entry, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.dismissed?).to be true
    end

    it "saves one memory when the same accept is sent twice" do
      suggestion = create_suggestion(memory_suggestion: "Always warm the cache")

      expect {
        2.times do
          patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
                params: { action_type: "accept", save_memory: true }, as: :json
        end
      }.to change(::AgentMemory::Entry, :count).by(1)

      expect(response).to have_http_status(:unprocessable_content)
      expect(suggestion.reload.accepted?).to be true
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — save_memory on accepted suggestion" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "can save memory on an accepted suggestion (independent of job acceptance)" do
      suggestion = create_suggestion(memory_suggestion: "Always warm the cache")
      suggestion.accept!

      expect {
        patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
              params: { action_type: "save_memory" }, as: :json
      }.to change(::AgentMemory::Entry, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to be_present
      expect(suggestion.reload.accepted?).to be true
    end
  end

  describe "POST /api/v1/app/insight_suggestions/:id/discuss" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "creates a repository-scoped chat seeded with the insight context" do
      suggestion = create_suggestion(
        title: "Prepare failures need triage",
        category: "repeated_failure",
        severity: "high",
        confidence: 0.91,
        proposal_type: "create_job",
        suggested_prompt: "Fix repeated bundle install failures.",
        evidence: [
          { "kind" => "failure", "job_id" => job.id, "run_id" => 73616 }
        ]
      )

      expect {
        post "/api/v1/app/insight_suggestions/#{suggestion.id}/discuss", as: :json
      }.to change(ChatSession, :count).by(1)
        .and change(ChatMessage.where(role: "user"), :count).by(1)

      expect(response).to have_http_status(:created)
      chat = ChatSession.order(:id).last
      message_text = chat.messages.order(:id).last.content["text"]
      expect(parse_body["redirect_to"]).to eq("/chats/#{chat.id}")
      expect(chat.repository).to eq(repository)
      expect(message_text).to include("Title: Prepare failures need triage")
      expect(message_text).to include("Severity: high")
      expect(message_text).to include("Category: repeated_failure")
      expect(message_text).to include("Confidence: 0.91")
      expect(message_text).to include("Proposal type: create_job")
      expect(message_text).to include("Fix repeated bundle install failures.")
      expect(message_text).to include("/jobs/#{job.id}")
      expect(message_text).to include("/admin/runs/73616/transcript")
    end

    it "allows a repository collaborator to discuss a suggestion" do
      collaborator = Factories.user(email_address: "insight-discuss@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "read")
      suggestion = create_suggestion
      sign_in_as(collaborator)

      expect {
        post "/api/v1/app/insight_suggestions/#{suggestion.id}/discuss", as: :json
      }.to change(ChatSession.where(user: collaborator), :count).by(1)

      expect(response).to have_http_status(:created)
      expect(ChatSession.where(user: collaborator).order(:id).last.repository).to eq(repository)
    end

    it "returns 404 for a suggestion belonging to another user's repository" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_job = Factories.job_with_run(user: other_user, repository: other_repo, kind: "agent_insight", issue_number: nil)
      other_suggestion = AgentInsights::Suggestion.create!(
        job: other_job,
        repository: other_repo,
        title: "Other",
        category: "c",
        severity: "low",
        confidence: 0.5
      )

      post "/api/v1/app/insight_suggestions/#{other_suggestion.id}/discuss", as: :json

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "PATCH /api/v1/app/insight_suggestions/:id — unknown action" do
    before { enable_feature; sign_in_as(user) }

    it "returns 422" do
      suggestion = create_suggestion

      patch "/api/v1/app/insight_suggestions/#{suggestion.id}",
            params: { action_type: "explode" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "POST /api/v1/app/repositories/:id/run_insight_analysis" do
    before do
      enable_feature
      sign_in_as(user)
    end

    it "returns 404 when the feature is disabled" do
      disable_feature

      post "/api/v1/app/repositories/#{repository.id}/run_insight_analysis"

      expect(response).to have_http_status(:not_found)
    end

    it "returns 404 when the repository is inaccessible" do
      inaccessible_repository = Factories.repository(user: Factories.user)

      post "/api/v1/app/repositories/#{inaccessible_repository.id}/run_insight_analysis"

      expect(response).to have_http_status(:not_found)
      expect(Job.where(kind: "agent_insight", repository: inaccessible_repository)).to be_empty
    end

    it "creates an agent_insight job and workflow" do
      post "/api/v1/app/repositories/#{repository.id}/run_insight_analysis"

      expect(response).to have_http_status(:ok)
      expect(Job.where(kind: "agent_insight", repository: repository).count).to eq(1)
      workflow = Job.find_by!(kind: "agent_insight", repository: repository).workflows.last
      expect(workflow.work_unit).to be_present
    end

    it "does not create a duplicate when an insight job is already running" do
      existing_job = user.jobs.create!(
        repository: repository,
        kind: "agent_insight",
        issue_number: nil,
        issue_title: "Insight",
        owner_user: user
      )

      expect {
        post "/api/v1/app/repositories/#{repository.id}/run_insight_analysis"
      }.not_to change(Job, :count)

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("message")
    end
  end
end
