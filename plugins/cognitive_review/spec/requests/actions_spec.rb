require "rails_helper"
require_relative "../support/review_fixtures"
RSpec.describe "cognitive_review actions", type: :request do
  include CognitiveReviewFixtures
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:plugin) { PluginRecord.find_or_create_by!(name: "cognitive_review") }

  before do
    plugin.update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(user)
  end

  def rows(key = nil, **extra)
    body = { account: user.id, provider: "cognitive_review.notes", route: "/", selection: [], command: key, query: "" }
    post "/api/v1/app/actions/#{key ? 'lookup' : 'discover'}", params: body.merge(extra), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "only offers acknowledgement for unhandled review notes and rejects stale targets" do
    job = Factories.job_with_run(user:, repository:, step_attrs: { kind: "post_implementation_review" })
    run = job.initial_run
    version = DiffReviewVersions::Creator.call(job:, workflow: job.latest_workflow, run:, base_sha: "base", head_sha: "head", files: [])
    note = submit_note(run:, diff_review_version: version, path: "example.rb", side: "new", start_line: 1,
      end_line: 2, title: "Check retry", explanation: "Inspect the guard", reason_codes: %w[state], confidence: 0.8, priority: "high")
    target = rows("acknowledge").fetch(0)
    expect(target["id"]).to eq("#{job.id}:#{note.id}")
    post "/api/v1/app/jobs/#{job.id}/review_notes/#{note.id}/acknowledge", params: { action_account: user.id, action_revision: target["revision"] }, as: :json
    expect(note.reload.state).to eq("acknowledged")
    expect(rows(current: target)).to be_empty
    expect(rows.pluck("key")).to contain_exactly("discuss", "reply")
  end
end
