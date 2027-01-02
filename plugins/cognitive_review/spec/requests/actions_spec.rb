require "rails_helper"
require_relative "../support/review_fixtures"
RSpec.describe "cognitive_review actions", type: :request do
  include ActionLookupQueries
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

  def review_version(repo)
    job = Factories.job_with_run(user: repo.user, repository: repo, step_attrs: { kind: "post_implementation_review" })
    DiffReviewVersions::Creator.call(job:, workflow: job.latest_workflow, run: job.initial_run, base_sha: "base", head_sha: "head", files: [])
  end

  def review_note(version, line = 1, state: "open")
    submit_note(run: version.job.initial_run, diff_review_version: version, path: "example.rb", side: "new", start_line: line,
      end_line: line, title: "Inspect range #{line}", explanation: "Check the guard", reason_codes: %w[state], confidence: 0.8, priority: "high", state:)
  end

  it "finds an older open note beyond a picker full of handled and read-only notes" do
    version = review_version(repository)
    note = review_note(version)
    other = Factories.repository(user: admin, review_policy: "self")
    RepositoryMembership.create!(repository: other, user:, role: "read")
    restricted = review_version(other)
    Actions::Catalog::MAX.times { |i| review_note(version, i + 2, state: "acknowledged") }
    expect(rows("acknowledge").pluck("id")).to eq(["#{note.job_id}:#{note.id}"])
    Actions::Catalog::MAX.times { |i| review_note(restricted, i + 1) }
    expect(rows.pluck("key")).to include("reply", "discuss", "acknowledge")
    expect(rows("reply", query: "range 1").pluck("id")).to include("#{note.job_id}:#{note.id}")
    expect(rows("discuss").pluck("id")).to all(start_with("#{note.job_id}:"))
  end

  it "anchors the draft on the server and refuses a reply after dismissal or account change" do
    note = review_note(review_version(repository))
    target = rows("reply").first
    path = "/api/v1/app/jobs/#{note.job_id}/review_notes/#{note.id}/reply"
    guard = { action_account: user.id, action_revision: target.fetch("revision"), body: "Explain the guard" }
    post path, params: guard.merge(action_account: admin.id), as: :json
    expect(response).to have_http_status(:conflict)
    post path, params: guard, as: :json
    expect(response).to have_http_status(:created)
    draft = note.job.diff_review_comments.sole
    expect(draft).to have_attributes(user:, state: "draft", path: note.path, new_line: note.end_line, diff_review_version_id: note.diff_review_version_id)
    expect(draft.context.fetch("review_note_id")).to eq(note.id)
    note.update!(state: "dismissed")
    post path, params: guard, as: :json
    expect(response).to have_http_status(:conflict)
    expect(note.job.diff_review_comments.reload.sole).to eq(draft)
  end

  it "batches review permission checks across jobs" do
    review_note(review_version(repository))
    expect(rows("reply")).to be_present
    baseline = lookup_queries("reply")
    more = Array.new(5) { review_note(review_version(Factories.repository(user:))) }
    expect(lookup_queries("reply")).to be <= baseline
    expect(rows("reply").pluck("id")).to include(*more.map { |note| "#{note.job_id}:#{note.id}" })
  end

  it "matches review eligibility for readers with and without approval privileges" do
    repos = %w[self two_person final_say final_say].map do |policy|
      repo = Factories.repository(user: admin, review_policy: policy)
      RepositoryMembership.create!(repository: repo, user:, role: "read")
      repo
    end
    repos.last.final_approvers << user
    notes = repos.map { |repo| review_note(review_version(repo)) }
    eligible = notes.select { |note| JobPolicy.new(user, note.job).review? }
    expect(rows("reply").pluck("id")).to match_array(eligible.map { |note| "#{note.job_id}:#{note.id}" })
  end

  it "does not save a draft when the plugin is disabled after selection" do
    note = review_note(review_version(repository))
    target = rows("reply").first
    plugin.update!(enabled: false)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    post "/api/v1/app/jobs/#{note.job_id}/review_notes/#{note.id}/reply",
      params: { action_account: user.id, action_revision: target.fetch("revision"), body: "A draft" }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(note.job.diff_review_comments).to be_empty
  end
end
