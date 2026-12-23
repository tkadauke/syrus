require "rails_helper"

RSpec.describe "API: /api/v1/app/repositories/:id/preview_preference", type: :request do
  let(:user) { Factories.user }
  let(:other_user) { Factories.user(email_address: "other@example.com") }
  let(:repository) { Factories.repository(user: user) }
  let(:path) { "/api/v1/app/repositories/#{repository.id}/preview_preference" }

  it "requires authentication" do
    get path

    expect(response).to have_http_status(:unauthorized)
  end

  it "defaults to ask and persists the signed-in user's choice" do
    sign_in_as(user)

    get path
    expect(JSON.parse(response.body)).to include("mode" => "ask", "modes" => %w[static interactive ask])

    patch path, params: { mode: "interactive" }
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)["mode"]).to eq("interactive")
    expect(RepositoryPreviewPreference.find_by!(user: user, repository: repository).mode).to eq("interactive")
  end

  it "rejects unknown modes" do
    sign_in_as(user)

    patch path, params: { mode: "trusted" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(RepositoryPreviewPreference.count).to eq(0)
  end

  it "never reads or writes another user's preference" do
    RepositoryPreviewPreference.create!(user: other_user, repository: repository, mode: "interactive")
    sign_in_as(user)

    get path
    expect(JSON.parse(response.body)["mode"]).to eq("ask")

    patch path, params: { mode: "static" }
    expect(RepositoryPreviewPreference.find_by!(user: other_user, repository: repository).mode).to eq("interactive")
    expect(RepositoryPreviewPreference.find_by!(user: user, repository: repository).mode).to eq("static")
  end

  it "does not expose repositories the user cannot read" do
    foreign = Factories.repository(user: other_user, name: "private-repo")
    sign_in_as(user)

    get "/api/v1/app/repositories/#{foreign.id}/preview_preference"

    expect(response).to have_http_status(:not_found)
  end
end
