require "rails_helper"

RSpec.describe "API: /api/v1/app/repositories/:repository_id/memberships", type: :request do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner, owner: "acme", name: "widgets") }

  def parse_body
    JSON.parse(response.body)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/repositories/#{repository.id}/memberships"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  describe "as a repository admin" do
    before { sign_in_as(owner) }

    it "lists the seeded owner membership" do
      get "/api/v1/app/repositories/#{repository.id}/memberships"

      expect(response).to have_http_status(:ok)
      expect(parse_body["memberships"]).to contain_exactly(
        include("role" => "admin", "user" => include("id" => owner.id), "github_permission_mismatch_reason" => nil)
      )
      expect(parse_body.dig("repository", "id")).to eq(repository.id)
      expect(parse_body["github_collaborator_discrepancies"]).to eq([])
    end

    it "surfaces a stored GitHub permission mismatch on a membership" do
      membership = repository.repository_memberships.find_by(user: owner)
      membership.update!(github_permission_mismatch_reason: "not_a_github_collaborator", github_permission_mismatch_checked_at: Time.current)

      get "/api/v1/app/repositories/#{repository.id}/memberships"

      expect(parse_body["memberships"]).to contain_exactly(
        include("github_permission_mismatch_reason" => "not_a_github_collaborator", "github_permission_mismatch_checked_at" => be_present)
      )
    end

    it "surfaces GitHub-only collaborator discrepancies" do
      repository.github_collaborator_discrepancies.create!(github_login: "external-dev", github_permission: "write", checked_at: Time.current)

      get "/api/v1/app/repositories/#{repository.id}/memberships"

      expect(parse_body["github_collaborator_discrepancies"]).to contain_exactly(
        include("github_login" => "external-dev", "github_permission" => "write")
      )
    end

    it "adds a user by email at the chosen role" do
      repository
      invitee = Factories.user(email_address: "invitee@example.com")

      expect {
        post "/api/v1/app/repositories/#{repository.id}/memberships", params: { email: "invitee@example.com", role: "write" }, as: :json
      }.to change(RepositoryMembership, :count).by(1)

      expect(response).to have_http_status(:created)
      membership = repository.repository_memberships.find_by(user: invitee)
      expect(membership.role).to eq("write")
      expect(parse_body["membership"]).to include("id" => membership.id, "role" => "write", "user" => include("id" => invitee.id))
    end

    it "rejects an unknown email" do
      owner.update!(locale: "de")

      post "/api/v1/app/repositories/#{repository.id}/memberships", params: { email: "nobody@example.com", role: "write" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.repository_memberships.user_not_found", locale: :de))
    end

    it "rejects an invalid role" do
      Factories.user(email_address: "invitee@example.com")

      post "/api/v1/app/repositories/#{repository.id}/memberships", params: { email: "invitee@example.com", role: "owner" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "rejects adding a user who is already a member" do
      post "/api/v1/app/repositories/#{repository.id}/memberships", params: { email: owner.email_address, role: "write" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.repository_memberships.already_member", email: owner.email_address))
    end

    it "changes an existing member's role" do
      member = Factories.user
      membership = repository.repository_memberships.create!(user: member, role: "read")

      patch "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}", params: { role: "write" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(membership.reload.role).to eq("write")
      expect(parse_body["membership"]).to include("id" => membership.id, "role" => "write")
    end

    it "removes a member" do
      member = Factories.user
      membership = repository.repository_memberships.create!(user: member, role: "read")

      expect {
        delete "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}"
      }.to change(RepositoryMembership, :count).by(-1)

      expect(response).to have_http_status(:ok)
      expect(RepositoryMembership.exists?(membership.id)).to be false
      expect(parse_body["id"]).to eq(membership.id)
    end

    it "refuses to remove the last admin" do
      membership = repository.repository_memberships.find_by(user: owner)

      delete "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}"

      expect(response).to have_http_status(:unprocessable_content)
      expect(RepositoryMembership.exists?(membership.id)).to be true
    end

    it "refuses to demote the last admin" do
      membership = repository.repository_memberships.find_by(user: owner)

      patch "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}", params: { role: "write" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(membership.reload.role).to eq("admin")
    end

    it "allows demoting an admin when another admin remains" do
      other_admin = Factories.user
      repository.repository_memberships.create!(user: other_admin, role: "admin")
      membership = repository.repository_memberships.find_by(user: owner)

      patch "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}", params: { role: "write" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(membership.reload.role).to eq("write")
    end
  end

  describe "as a non-admin repository member" do
    it "404s for a write-tier member (memberships are admin-tier only)" do
      writer = Factories.user
      repository.repository_memberships.create!(user: writer, role: "write")
      sign_in_as(writer)

      get "/api/v1/app/repositories/#{repository.id}/memberships"

      expect(response).to have_http_status(:not_found)
    end

    it "404s for a user with no membership on the repository" do
      outsider = Factories.user
      sign_in_as(outsider)

      get "/api/v1/app/repositories/#{repository.id}/memberships"

      expect(response).to have_http_status(:not_found)
    end
  end
end
