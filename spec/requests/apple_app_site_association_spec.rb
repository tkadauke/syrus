require "rails_helper"

RSpec.describe "Apple app site association", type: :request do
  around do |example|
    original = ENV["SYRUS_IOS_ASSOCIATED_APP_IDS"]
    example.run
  ensure
    ENV["SYRUS_IOS_ASSOCIATED_APP_IDS"] = original
  end

  it "publishes configured applications and only supported universal-link paths" do
    ENV["SYRUS_IOS_ASSOCIATED_APP_IDS"] = "ABCDE12345.app.syrus.ios, FGHIJ67890.example.custom"

    get "/.well-known/apple-app-site-association"

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/json")
    details = response.parsed_body.dig("applinks", "details")
    expect(details.map { |entry| entry.fetch("appID") }).to eq(%w[ABCDE12345.app.syrus.ios FGHIJ67890.example.custom])
    expect(details.first.fetch("components").map { |component| component.fetch("/") }).to contain_exactly(
      "/jobs/*", "/chats/*", "/epics/*", "/workflows/*", "/repositories", "/repositories/*", "/dashboard/jobs",
      "/permissions/inbox", "/notifications"
    )
    expect(response.headers["Cache-Control"]).to include("public")
  end

  it "does not advertise universal links until an application identifier is configured" do
    ENV.delete("SYRUS_IOS_ASSOCIATED_APP_IDS")

    get "/.well-known/apple-app-site-association"

    expect(response).to have_http_status(:not_found)
  end

  it "ignores malformed application identifiers" do
    ENV["SYRUS_IOS_ASSOCIATED_APP_IDS"] = "not-an-app-id"

    get "/.well-known/apple-app-site-association"

    expect(response).to have_http_status(:not_found)
  end
end
