require "rails_helper"

RSpec.describe "App API achievements", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let_it_be(:other_user) { Factories.user }
  let!(:instance_unlock) { Achievements::Unlock.record!("honor.sine_macula", subject: Factories.epic, evidence: { "secret" => "x" }).first }
  let_it_be(:own_job) { Factories.job_record(repository: Factories.repository(user: user)) }
  let!(:own_unlock) { Achievements::Unlock.record!("honor.initium", user_id: user.id, subject: own_job).first }
  let!(:other_unlock) { Achievements::Unlock.record!("honor.initium", user_id: other_user.id, subject: Factories.job_record).first }

  def body = JSON.parse(response.body)

  def set_enabled(value)
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: value, disableable: true)
  end

  before { set_enabled(true) }

  describe "unauthenticated and disabled" do
    it "requires a session" do
      get "/api/v1/app/achievements"
      expect(response).to have_http_status(:unauthorized)
    end

    it "is not served while the plugin is disabled" do
      set_enabled(false)
      sign_in_as(user)

      get "/api/v1/app/achievements"

      expect(response).to have_http_status(:not_found)
      expect(Achievements::Unlock.all).to contain_exactly(instance_unlock, own_unlock, other_unlock)
    end
  end

  describe "as a user" do
    before { sign_in_as(user) }

    it "finds a displayed multiword title among eligible instance awards" do
      Achievements::Unlock.record!("honor.genesis", subject: own_job)
      %w[acknowledge replay].each do |command|
        post "/api/v1/app/actions/lookup", params: {
          provider: "achievements.report", account: user.id, route: "/instance",
          focus: { type: "achievements_report", id: "annals", revision: "1" },
          selection: [], command: command, query: "sine Macula"
        }, as: :json
        expect(body.fetch("rows").sole).to include("id" => instance_unlock.id.to_s, "label" => "Sine Macula")
      end
    end

    it "scopes the action picker to pending personal awards and respects disablement" do
      request_body = { provider: "achievements.report", account: user.id, route: "/profiles/#{user.id}",
        focus: { type: "achievements_report", id: "honors", revision: "1" }, selection: [], command: "acknowledge", query: "" }
      path = "/api/v1/app/actions/lookup"
      post path, params: request_body, as: :json
      expect(body.fetch("rows").pluck("id")).to eq([ own_unlock.id.to_s ])
      own_unlock.acknowledge!(user.id)
      post path, params: request_body, as: :json
      expect(body.fetch("rows")).to be_empty
      set_enabled(false)
      post path, params: request_body, as: :json
      expect(response).to have_http_status(:conflict)
    end

    it "does not clear acknowledgments added after the confirmation was prepared" do
      get "/api/v1/app/achievements/annals"
      revision = body.fetch("action_revision")
      post "/api/v1/app/achievements/#{own_unlock.id}/acknowledge", params: { action_revision: revision }, as: :json
      expect(response).to have_http_status(:ok)
      post "/api/v1/app/achievements/reset_acknowledgments", params: { action_revision: revision }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(own_unlock.acknowledgments.where(user_id: user.id)).to exist
    end

    it "lists only visible unlocks without evidence or subject references" do
      get "/api/v1/app/achievements"

      expect(response).to have_http_status(:ok)
      expect(body["achievements"].map { |row| row["id"] }).to contain_exactly(instance_unlock.id, own_unlock.id)
      expect(response.body).not_to include("secret")
      expect(body["achievements"].flat_map(&:keys)).not_to include("evidence", "subject_id", "user_id")
    end

    it "separates another member's personal Honors from the instance Annals" do
      get "/api/v1/app/achievements/profiles/#{other_user.id}"

      expect(response).to have_http_status(:ok)
      expect(body["owner"]).to be(false)
      expect(body["achievements"].map { |row| row["id"] }).to eq([ other_unlock.id ])
      expect(body["achievements"].first).not_to include("acknowledged", "acknowledged_at")

      get "/api/v1/app/achievements/annals"
      expect(body["achievements"].map { |row| row["id"] }).to eq([ instance_unlock.id ])
      expect(body["locked"].all? { |row| row["scope"] == "instance" }).to be(true)
    end

    it "includes the owner's own acknowledgment state in profile Honors" do
      own_unlock.acknowledge!(user.id)

      get "/api/v1/app/achievements/profiles/#{user.id}"

      expect(response).to have_http_status(:ok)
      expect(body["owner"]).to be(true)
      expect(body["achievements"].sole).to include(
        "id" => own_unlock.id,
        "acknowledged" => true,
        "acknowledged_at" => be_present
      )
    end

    it "redirects the old collection URL to the viewer's profile Honors" do
      get "/achievements"
      expect(response).to redirect_to("/profiles/#{user.id}#honors")
    end

    it "returns pending reveals and drops one once acknowledged" do
      get "/api/v1/app/achievements/pending"
      expect(body["achievements"].pluck("id")).to contain_exactly(instance_unlock.id, own_unlock.id)

      post "/api/v1/app/achievements/#{own_unlock.id}/acknowledge"
      expect(response).to have_http_status(:ok)
      expect(body.dig("achievement", "acknowledged")).to be(true)

      get "/api/v1/app/achievements/pending"
      expect(body["achievements"].map { |row| row["id"] }).to eq([ instance_unlock.id ])
    end

    it "lists every still-locked production definition without fixture keys" do
      get "/api/v1/app/achievements"

      locked = body["locked"]
      unlocked = [ instance_unlock.definition_key, own_unlock.definition_key ]
      expected = Achievements::Registry.default.definitions.reject { |definition| unlocked.include?(definition.key) }
      expect(locked).to match_array(expected.map do |definition|
        if definition.hidden?
          { "hidden" => true, "scope" => definition.scope.to_s }
        else
          a_hash_including("hidden" => false, "key" => definition.key, "scope" => definition.scope.to_s)
        end
      end)
      expect(response.body).not_to include("example.")
    end

    it "does not leak an orphaned fixture unlock through collection, pending, replay, or acknowledgment" do
      retired = Achievements::Registry.default.fetch("honor.initium").with(key: "example.retired")
      registry = Achievements::Registry.new([ retired ])
      orphan, = Achievements::Unlock.record!(retired.key, user_id: user.id, registry:)

      get "/api/v1/app/achievements"
      expect(response.body).not_to include("example.retired")
      get "/api/v1/app/achievements/pending"
      expect(response.body).not_to include("example.retired")
      post "/api/v1/app/achievements/#{orphan.id}/acknowledge"
      expect(response).to have_http_status(:not_found)
      post "/api/v1/app/achievements/#{orphan.id}/replay"
      expect(response).to have_http_status(:not_found)
      expect(Achievements::Unlock.exists?(orphan.id)).to be(true)
    end

    it "links evidence only to subjects the viewer can access" do
      accessible = own_job

      get "/api/v1/app/achievements"

      rows = body["achievements"].index_by { |row| row["id"] }
      expect(rows[own_unlock.id]["evidence_link"]).to eq("kind" => "job", "id" => accessible.id, "slug" => accessible.slug)
      expect(rows[instance_unlock.id]["evidence_link"]).to be_nil
      expect(response.body).not_to include(Epic.find(instance_unlock.subject_id).slug)
    end

    it "filters pending reveals to an accessible Job and yields nothing for an inaccessible one" do
      accessible = own_job

      get "/api/v1/app/achievements/pending", params: { subject_type: "job", subject_id: accessible.id }
      expect(body["achievements"].map { |row| row["id"] }).to eq([ own_unlock.id ])

      get "/api/v1/app/achievements/pending", params: { subject_type: "job", subject_id: other_unlock.subject_id }
      expect(body["achievements"]).to eq([])
    end

    it "hides other users' unlocks as not found" do
      post "/api/v1/app/achievements/#{other_unlock.id}/acknowledge"
      expect(response).to have_http_status(:not_found)

      post "/api/v1/app/achievements/#{other_unlock.id}/replay"
      expect(response).to have_http_status(:not_found)
      expect(Achievements::Acknowledgment.count).to eq(0)
    end

    it "replays a reveal and resets only the caller's acknowledgments" do
      Achievements::Reveals.new(user).acknowledge!(own_unlock.id)
      Achievements::Reveals.new(other_user).acknowledge!(other_unlock.id)

      post "/api/v1/app/achievements/#{own_unlock.id}/replay"
      expect(response).to have_http_status(:ok)
      expect(body.dig("achievement", "acknowledged")).to be(false)

      Achievements::Reveals.new(user).acknowledge!(instance_unlock.id)
      post "/api/v1/app/achievements/reset_acknowledgments"
      expect(body["reset"]).to eq(1)
      expect(Achievements::Acknowledgment.pluck(:user_id)).to eq([ other_user.id ])
    end

    it "forbids the admin reset for non-admins" do
      Achievements::Reveals.new(user).acknowledge!(own_unlock.id)

      post "/api/v1/app/admin/achievements/reset_acknowledgments", params: { confirm: Achievements::Reveals::CONFIRM_RESET_ALL }

      expect(response).to have_http_status(:forbidden)
      expect(Achievements::Acknowledgment.count).to eq(1)
    end
  end

  describe "as an admin" do
    before { sign_in_as(admin) }

    it "requires explicit confirmation before resetting everyone" do
      Achievements::Reveals.new(user).acknowledge!(own_unlock.id)

      post "/api/v1/app/admin/achievements/reset_acknowledgments"
      expect(response).to have_http_status(:unprocessable_content)
      expect(body.dig("error", "code")).to eq("confirmation_required")
      expect(Achievements::Acknowledgment.count).to eq(1)
    end

    it "resets all acknowledgments and leaves unlocks and timestamps untouched" do
      Achievements::Reveals.new(user).acknowledge!(own_unlock.id)
      Achievements::Reveals.new(other_user).acknowledge!(instance_unlock.id)
      snapshot = Achievements::Unlock.order(:id).map(&:attributes)

      post "/api/v1/app/admin/achievements/reset_acknowledgments", params: { confirm: Achievements::Reveals::CONFIRM_RESET_ALL }

      expect(response).to have_http_status(:ok)
      expect(body["reset"]).to eq(2)
      expect(Achievements::Acknowledgment.count).to eq(0)
      expect(Achievements::Unlock.order(:id).map(&:attributes)).to eq(snapshot)
    end
  end

  describe "historical unlocks" do
    let_it_be(:subject_job) { Factories.job_record }
    let!(:historical_instance) do
      Achievements::Unlock.record!("honor.genesis", subject: subject_job, at: 1.year.ago, award_source: "historical").first
    end
    let!(:historical_personal) do
      Achievements::Unlock.record!("honor.architectus", user_id: user.id, subject: Factories.epic, at: 2.years.ago, award_source: "historical").first
    end

    before { sign_in_as(user) }

    it "lists them in collections as already seen, without making them pending" do
      get "/api/v1/app/achievements/annals"
      row = body["achievements"].find { |entry| entry["key"] == "honor.genesis" }
      expect(row).to include("award_source" => "historical", "acknowledged" => true)
      expect(row["materialized_at"]).to be_present

      get "/api/v1/app/achievements/profiles/#{user.id}"
      expect(body["achievements"].map { |entry| entry["key"] }).to include("honor.architectus")

      get "/api/v1/app/achievements/pending"
      expect(body["achievements"].map { |entry| entry["key"] }).not_to include("honor.genesis", "honor.architectus")

      get "/api/v1/app/achievements/pending", params: { subject_type: "job", subject_id: subject_job.id }
      expect(body["achievements"]).to be_empty
      expect(Achievements::Acknowledgment.where(unlock_id: [ historical_instance.id, historical_personal.id ])).to be_empty
    end

    it "makes only the requester's replay pending" do
      post "/api/v1/app/achievements/#{historical_instance.id}/replay"
      expect(response).to have_http_status(:ok)
      expect(body.dig("achievement", "acknowledged")).to be(false)

      get "/api/v1/app/achievements/pending"
      expect(body["achievements"].map { |entry| entry["key"] }).to include("honor.genesis")

      sign_in_as(other_user)
      get "/api/v1/app/achievements/pending"
      expect(body["achievements"].map { |entry| entry["key"] }).not_to include("honor.genesis")
    end
  end
end
