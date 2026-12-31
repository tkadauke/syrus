require "rails_helper"

RSpec.describe Admin::PermissionParityDiagnostics do
  it "summarizes effective policy by actor and invocation" do
    now = Time.current
    events = OperationalLogEvent.where(role: "web", hostname: "parity-test", level: "info", message: "Decision")
    events.create!(source: "unrelated", occurred_at: now)
    decisions = events.where(source: Permissions::DecisionAudit::LOG_SOURCE)
    allowed = decisions.create!(occurred_at: now - 1.second,
      context: { "capability" => "syrus.jobs@v1", "role" => "chat_planner",
        "policy" => "allow", "effective_policy" => "allow", "actor_type" => "User",
        "actor_id" => 7, "invocation_fingerprint" => "abc" })
    asked = decisions.create!(occurred_at: now - 2.seconds,
      context: { "capability" => "workspace.files@v1", "role" => "workflow_implement",
        "policy" => "ask", "effective_policy" => "ask", "actor_type" => "Coworkers::Coworker",
        "actor_id" => 8, "invocation_fingerprint" => "def" })

    payload = described_class.new(relation: events).as_json

    expect(payload[:events].pluck(:id)).to eq([ allowed.id, asked.id ])
    expect(described_class.new(relation: events, limit: 1).as_json[:events].pluck(:id)).to eq([ allowed.id ])

    expect(payload).to include(total: 2, policies: { "allow" => 1, "ask" => 1 })
    expect(payload[:by_role]).to eq("chat_planner" => 1, "workflow_implement" => 1)
    expect(payload[:by_actor]).to eq("Coworkers::Coworker:8" => 1, "User:7" => 1)
    expect(payload[:by_invocation]).to eq("abc" => 1, "def" => 1)
  end
end
