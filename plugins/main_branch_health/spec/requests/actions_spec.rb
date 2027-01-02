require "rails_helper"

RSpec.describe "main_branch_health actions", type: :request do
  include ActionLookupQueries
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:plugin) { PluginRecord.find_or_create_by!(name: "main_branch_health") }

  before do
    plugin.update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(user)
  end

  def rows(key = nil, **extra)
    body = { account: user.id, provider: "main_branch_health.health", route: "/", selection: [], command: key, query: "" }
    post "/api/v1/app/actions/#{key ? 'lookup' : 'discover'}", params: body.merge(extra), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "requires admin scope and binds grading to the observed head" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "a" * 40)
    Factories.repository(user: admin, main_branch_health_enabled: true, last_health_checked_sha: "c" * 40)
    expect(rows("ci").pluck("id")).to eq([ repository.id.to_s ])
    target = rows("graders").fetch(0)
    expect(target["revision"]).to eq("a" * 40)
    expect(rows("repair")).to be_empty
    repository.update!(last_health_checked_sha: "b" * 40)
    expect(rows(current: target)).to be_empty
    post "/api/v1/app/repositories/#{repository.id}/run_main_branch_graders",
      params: { action_account: user.id, action_revision: target["revision"] }, as: :json
    expect(response).to have_http_status(:conflict)
    repository.update!(archived_at: Time.current)
    expect(rows("graders")).to be_empty
  end

  def broken_repository
    Factories.repository(user:, main_branch_health_enabled: true, main_branch_repair_enabled: true,
      ci_health: "broken", last_health_checked_sha: "a" * 40)
  end

  it "batches repair gates and leaves grading and CI available when a repair is blocked" do
    first = broken_repository
    commands = %w[graders ci repair]
    commands.each { |key| expect(rows(key).pluck("id")).to include(first.id.to_s) }
    baseline = commands.index_with { |key| lookup_queries(key) }
    more = Array.new(5) { broken_repository }
    commands.each { |key| expect(lookup_queries(key)).to be <= baseline.fetch(key) }

    Factories.job_record(user:, repository: first, kind: "direct", issue_number: nil, issue_title: MainHealthChangedService::FIX_MAIN_TITLE)
    failed = more.pop
    Factories.job_record(user:, repository: failed, kind: "direct", issue_number: nil, issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
      state: "failed", issue_body: "Commit: #{failed.last_health_checked_sha}")
    expect(rows("repair").pluck("id")).to match_array(more.map { |repo| repo.id.to_s })
    %w[graders ci].each { |key| expect(rows(key).pluck("id")).to include(first.id.to_s, failed.id.to_s) }
  end
end
