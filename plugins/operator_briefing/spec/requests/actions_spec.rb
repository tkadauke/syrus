require "rails_helper"

RSpec.describe "operator_briefing actions", type: :request do
  include ActionLookupQueries
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:plugin) { PluginRecord.find_or_create_by!(name: "operator_briefing") }

  before do
    plugin.update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(user)
  end

  def rows(key = nil, **extra)
    body = { account: user.id, provider: "operator_briefing.briefings", route: "/", selection: [], command: key, query: "" }
    post "/api/v1/app/actions/#{key ? 'lookup' : 'discover'}", params: body.merge(extra), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "withdraws a source once confirmed and live commands when unsubscribed" do
    sub = OperatorBriefing::BriefingSubscription.create!(user:, repository:, enabled: true)
    job = Factories.job_record(user:, repository:, kind: "direct", issue_number: nil, issue_title: "Briefing")
    briefing = OperatorBriefing::Briefing.create!(job:, repository:, owner_user: user, window_start: 1.day.ago, window_end: Time.current)
    source = OperatorBriefing::SourcePreference.suggest!(user:, source_key: "jobs", enabled: false)
    expect(rows.pluck("key")).to include("sources", "subscription", "confirm", "regenerate", "feedback", "discuss")
    expect(rows("feedback").pluck("id")).to include(briefing.id.to_s)
    expect(rows("dive")).to be_empty
    briefing.revisions.create!(revision_number: 1, generated_at: Time.current, content_blocks: [])
    expect(rows("dive").pluck("id")).to include(briefing.id.to_s)
    target = rows("confirm").fetch(0)
    post "/api/v1/app/briefing/source_preferences/#{source.id}/confirm", params: { action_account: user.id, action_revision: target["revision"] }, as: :json
    expect(source.reload.confirmed_at).to be_present
    expect(rows(current: target).pluck("key")).not_to include("confirm")
    sub.update!(enabled: false)
    expect(rows("discuss")).to be_empty
  end

  def live_reading(repo)
    OperatorBriefing::BriefingSubscription.find_or_create_by!(user:, repository: repo, enabled: true)
    job = Factories.job_record(user:, repository: repo, kind: "direct", issue_number: nil, issue_title: "Briefing")
    reading = OperatorBriefing::Briefing.create!(job:, repository: repo, owner_user: user, window_start: 1.day.ago, window_end: Time.current)
    reading.revisions.create!(revision_number: 1, generated_at: Time.current, content_blocks: [])
    reading
  end

  %w[dive discuss feedback].each do |command|
    it "rejects #{command} after regeneration or unsubscribing while the form is open" do
      reading = live_reading(repository)
      path = "/api/v1/app/briefing/" + (command == "feedback" ? command : "#{reading.id}/#{command}")
      params = { action_account: user.id, action_revision: rows(command).first.fetch("revision"),
        dive: { selected_text: "Explain" }, discussion: { message: "Explain" }, feedback: { briefing_id: reading.id, note: "Explain" } }
      revision = reading.revisions.create!(revision_number: 2, generated_at: Time.current, content_blocks: [])
      post path, params:, as: :json
      expect(response).to have_http_status(:conflict)
      OperatorBriefing::BriefingSubscription.find_by!(user:, repository:).update!(enabled: false)
      post path, params: params.merge(action_revision: revision.id.to_s), as: :json
      expect(response).to have_http_status(:conflict)
      expect(reading.feedbacks).to be_empty
    end
  end

  it "accepts feedback for the subscribed live revision" do
    reading = live_reading(repository)
    post "/api/v1/app/briefing/feedback", params: { feedback: { briefing_id: reading.id, note: "Clear" },
      action_account: user.id, action_revision: rows("feedback").first.fetch("revision") }, as: :json
    expect(response).to have_http_status(:created)
    expect(reading.feedbacks.sole.note).to eq("Clear")
  end

  it "looks up latest revisions in one batch across subscriptions" do
    live_reading(repository)
    expect(rows("dive")).to be_present
    baseline = lookup_queries("dive")
    more = Array.new(5) { live_reading(Factories.repository(user:)) }
    expect(lookup_queries("dive")).to be <= baseline
    targets = rows("dive").index_by { |row| row["id"] }
    more.each { |record| expect(targets.fetch(record.id.to_s)["revision"]).to eq(record.latest_revision.id.to_s) }
  end

  it "withdraws the previous target when a newer briefing replaces it on the same tab" do
    previous = live_reading(repository)
    target = rows("feedback").first
    current = live_reading(repository)
    expect(rows("feedback").pluck("id")).to eq([current.id.to_s])
    post "/api/v1/app/briefing/feedback", params: { feedback: { briefing_id: previous.id, note: "Outdated" },
      action_account: user.id, action_revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(previous.feedbacks).to be_empty
  end
end
