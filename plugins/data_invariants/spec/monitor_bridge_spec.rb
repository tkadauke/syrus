require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe DataInvariants::MonitorBridge, type: :request do
  subject(:provider) { described_class }

  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:viewer) { Factories.user(admin: false) }
  let_it_be(:target) { DataInvariants::Target.create!(name: "Local", adapter: "syrus") }
  let_it_be(:rule) { target.rules.create!(name: "Local rule", severity: "critical") }
  let(:flag) { "SYRUS_INVARIANT_MONITOR_BRIDGE" }
  let(:token) { admin.generate_api_token! }
  let(:contexts) { { invariant_reports: Syrus::Plugin::Context::InvariantContext.new(user: admin, limit: 10) } }
  let(:declines) { { invariant_reports: Syrus::Plugin::Context::InvariantContext.new(user: viewer, limit: 10) } }

  it_behaves_like "a valid work_policy provider", plugin: "data_invariants", provider: "DataInvariants::MonitorBridge",
    contexts: -> { contexts }, decline_contexts: -> { declines }

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    # Simulate a previously activated rule without querying a real target.
    rule.update_columns(enabled: true)
    @episode = rule.violations.create!(target:, fingerprint: "secret_digest", identity_values: "secret_identity",
      identity_generation: 1, first_detected_at: 1.hour.ago, last_detected_at: Time.current,
      detection_count: 2, current_evidence: { note: "secret_row" })
  end

  around do |example|
    old = ENV.delete(flag)
    example.run
  ensure
    ENV[flag] = old
  end

  def report(**params)
    get "/api/v1/admin/invariants", headers: { "Authorization" => "Bearer #{token}" }, params: params
    expect(response).to be_successful
    response.parsed_body
  end

  def banner(user = admin)
    SystemAlerts.active_for(user:).find { |alert| alert.id == "invariant_violations:data_invariants" }
  end

  it "rolls back without changing recorded history, running checks or filing Jobs" do
    history = InvariantViolation.create!(invariant_key: "retry_storms", fingerprint: "old", subject_type: "Job",
      subject_id: 1, severity: "warning", first_detected_at: 2.days.ago, last_detected_at: 1.day.ago,
      resolved_at: 1.hour.ago, message_params: { job: "one", count: 5, window_minutes: 1, step: "test", classification: "failure" })
    expect(banner).to be_nil
    expect(report["violations"]).to be_empty
    expect do
      ENV[flag] = "1"
      expect(banner.cta[:path]).to eq("/data_invariants/violations")
      body = report(include_resolved: true)
      expect(body["ok"]).to be(false)
      expect(body["invariants"]).to include(a_hash_including("key" => "data_invariants", "violation_count" => 1))
      expect(body["violations"].sole).to include("subject_id" => @episode.id, "detection_count" => 2,
        "severity" => "critical", "details" => { "path" => "/data_invariants/violations/#{@episode.id}", "rule_id" => rule.id })
      expect(response.body).not_to include("secret_")
      expect(body["recently_resolved"].sole["id"]).to eq(history.id)
      ENV.delete(flag)
      expect(banner).to be_nil
      expect(report(include_resolved: true)).to include("violations" => [], "recently_resolved" => body["recently_resolved"])
    end.not_to change { [ Job.count, DataInvariants::Check.count, InvariantViolation.count, @episode.reload.attributes ] }
  end

  it "keeps scoped legacy requests, non-admins and disabled plugins isolated" do
    ENV[flag] = "1"
    rule.view_grants.create!(user_id: viewer.id, resource: "violations")
    expect(banner(viewer)).to be_nil
    get "/api/v1/admin/invariants", headers: { "Authorization" => "Bearer #{viewer.generate_api_token!}" }
    expect(response).to have_http_status(:forbidden)
    expect(report(only: "retry_storms")["violations"]).to be_empty
    expect(report(job_id: 1)["violations"]).to be_empty
    PluginRecord.find_by!(name: "data_invariants").update_column(:enabled, false)
    expect(report["violations"]).to be_empty
    expect(banner).to be_nil
  end

  it "limits the API sample while preserving the count and excludes suspended and external rules" do
    ENV[flag] = "1"
    expect(rule.job_mode).to eq("disabled")
    another = @episode.dup
    another.fingerprint = "secret_other"
    another.save!
    stub_const("Invariants::MonitorBridge::LIMIT", 1)
    body = report
    expect(body["invariants"]).to include(a_hash_including("key" => "data_invariants", "violation_count" => 2))
    expect(body["violations"].sole["subject_id"]).to eq(another.id)
    another.resolve!(reason: "Fixed")
    expect(report["violations"].sole["subject_id"]).to eq(@episode.id)
    rule.update_columns(enabled: false)
    expect(report["violations"]).to be_empty
    rule.update_columns(enabled: true)
    # No connection is needed to prove that external targets are filtered.
    target.update_columns(adapter: "mysql", credential_id: 1)
    expect(report["violations"]).to be_empty
    expect(banner).to be_nil
  end

  it "preserves the legacy report if the provider fails or returns malformed data" do
    ENV[flag] = "1"
    allow(described_class).to receive(:invariant_reports).and_return([ {} ])
    expect(banner).to be_nil
    allow(described_class).to receive(:invariant_reports).and_raise("Unavailable")
    expect(report.fetch("invariants").pluck("key")).to eq(Invariants.keys)
  end

  it "withdraws tolerated and resolved episodes" do
    ENV[flag] = "1"
    expect(report["violations"].sole.fetch("subject_id")).to eq(@episode.id)
    @episode.waive!(reason: "Reviewed")
    expect(report["violations"]).to be_empty
    @episode.resolve!(reason: "Repaired")
    expect(banner).to be_nil
  end
end
