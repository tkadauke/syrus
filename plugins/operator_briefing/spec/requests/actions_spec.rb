require "rails_helper"

RSpec.describe "operator_briefing actions", type: :request do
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
end
