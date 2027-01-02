require "rails_helper"

RSpec.describe "API: /api/v1/app/teams", type: :request do
  # The first User created in the process is auto-promoted to admin
  # (User#promote_first_user_to_admin) — create the admin first so the
  # other users are guaranteed non-admin regardless of reference order.
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:owner) { admin && Factories.user }
  let_it_be(:outsider) { admin && Factories.user }

  def parse_body
    JSON.parse(response.body)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/teams"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  describe "index" do
    it "lists only teams the current user belongs to" do
      mine = Team.create!(name: "Platform")
      mine.team_memberships.create!(user: owner, role: "member")
      Team.create!(name: "Growth")
      sign_in_as(owner)

      get "/api/v1/app/teams"

      expect(response).to have_http_status(:ok)
      expect(parse_body["teams"].map { |t| t["id"] }).to contain_exactly(mine.id)
    end

    it "lists every team for a global admin" do
      Team.create!(name: "Platform")
      Team.create!(name: "Growth")
      sign_in_as(admin)

      get "/api/v1/app/teams"

      expect(parse_body.fetch("teams").pluck("id")).to match_array(Team.ids)
    end

    it "loads member and repository counts without per-team queries" do
      sign_in_as(owner)
      teams = []
      measurements = [ 1, 5 ].map do |batch|
        batch.times do
          team = Team.create!(name: "Team #{teams.size}")
          team.team_memberships.create!(user: owner, role: "member")
          teams << team
        end
        metrics = capture_performance_budget { get "/api/v1/app/teams" }
        expect(response).to have_http_status(:ok)
        rows = parse_body.fetch("teams")
        expect(rows.pluck("id")).to match_array(teams.map(&:id))
        expect(rows).to all(include("member_count" => 1, "repository_count" => 0))
        metrics[:sql_count]
      end
      expect(measurements.last).to be <= measurements.first
    end
  end

  describe "create" do
    before { sign_in_as(owner) }

    it "creates a team and makes the creator its owner" do
      expect {
        post "/api/v1/app/teams", params: { team: { name: "Platform" } }, as: :json
      }.to change(Team, :count).by(1)

      expect(response).to have_http_status(:created)
      team = Team.find_by(name: "Platform")
      expect(team.owned_by?(owner)).to be true
      expect(parse_body.keys).to contain_exactly("v", "message", "team")
    end

    it "rejects a blank name" do
      post "/api/v1/app/teams", params: { team: { name: "" } }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "localizes validation errors in German" do
      owner.update!(locale: "de")

      post "/api/v1/app/teams", params: { team: { name: "" } }, as: :json

      expect(parse_body.dig("error", "message")).to eq(I18n.t!("api.teams.name_blank", locale: :de))
    end

    it "rejects a duplicate name" do
      Team.create!(name: "Platform")

      post "/api/v1/app/teams", params: { team: { name: "Platform" } }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "show" do
    it "is visible to a team member" do
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: owner, role: "member")
      sign_in_as(owner)

      get "/api/v1/app/teams/#{team.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("team", "id")).to eq(team.id)
    end

    it "paginates memberships and resolves the current page of a bookmarked member after removal" do
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: owner, role: "member")
      50.times do |index|
        user = Factories.user(email_address: "member#{index}@example.com")
        team.team_memberships.create!(user: user, role: "member")
      end
      sign_in_as(owner)

      get "/api/v1/app/teams/#{team.id}", params: { membership_page: 2 }

      expect(parse_body["memberships"].size).to eq(1)
      expect(parse_body["membership_pagination"]).to include("page" => 2, "per_page" => 50, "total" => 51, "total_pages" => 2)

      last_id = parse_body.fetch("memberships").first.fetch("id")
      bookmark = { membership_id: last_id }
      get "/api/v1/app/teams/#{team.id}", params: bookmark
      expect(parse_body.dig("membership_pagination", "page")).to eq(2)

      team.team_memberships.where.not(user: owner).order(:id).first.destroy!
      get "/api/v1/app/teams/#{team.id}", params: bookmark
      expect(parse_body.dig("membership_pagination", "page")).to eq(1)
      expect(parse_body.fetch("memberships").pluck("id")).to include(last_id)
    end

    it "404s for a non-member" do
      team = Team.create!(name: "Platform")
      sign_in_as(outsider)

      get "/api/v1/app/teams/#{team.id}"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "update" do
    it "allows the team owner to rename" do
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: owner, role: "owner")
      sign_in_as(owner)

      patch "/api/v1/app/teams/#{team.id}", params: { team: { name: "Core Platform" } }, as: :json

      expect(response).to have_http_status(:ok)
      expect(team.reload.name).to eq("Core Platform")
    end

    it "forbids a non-owner member from renaming" do
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: owner, role: "member")
      sign_in_as(owner)

      patch "/api/v1/app/teams/#{team.id}", params: { team: { name: "Core Platform" } }, as: :json

      expect(response).to have_http_status(:forbidden)
      expect(team.reload.name).to eq("Platform")
    end

    it "allows a global admin to rename regardless of membership" do
      team = Team.create!(name: "Platform")
      sign_in_as(admin)

      patch "/api/v1/app/teams/#{team.id}", params: { team: { name: "Core Platform" } }, as: :json

      expect(response).to have_http_status(:ok)
      expect(team.reload.name).to eq("Core Platform")
    end
  end

  describe "destroy" do
    it "allows the team owner to delete" do
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: owner, role: "owner")
      sign_in_as(owner)

      expect {
        delete "/api/v1/app/teams/#{team.id}"
      }.to change(Team, :count).by(-1)

      expect(response).to have_http_status(:ok)
      expect(parse_body.keys).to contain_exactly("v", "message")
    end

    it "forbids a non-owner member from deleting" do
      team = Team.create!(name: "Platform")
      team.team_memberships.create!(user: owner, role: "member")
      sign_in_as(owner)

      delete "/api/v1/app/teams/#{team.id}"

      expect(response).to have_http_status(:forbidden)
      expect(Team.exists?(team.id)).to be true
    end
  end
end
