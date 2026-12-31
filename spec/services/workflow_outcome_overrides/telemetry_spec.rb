require "rails_helper"

RSpec.describe WorkflowOutcomeOverrides::Telemetry do
  it "records a metric, operational audit, and transcript marker for consumed evidence" do
    exposed_token = "ghp_#{'a' * 24}"
    job = Factories.job_with_run(step_attrs: { kind: "grader", state: "failed" }, run_attrs: { state: "failed" })
    run = job.runs.sole
    identity = "rspec\nBearer #{exposed_token}"
    override = WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: "b" * 64 },
      job:, workflow: run.workflow, step: run.step, actor: job.user, gate_kind: "implementation_grader",
      gate_identity: identity, candidate_head_sha: "a" * 40, plan_version: "plan-v1", evidence_digest: "b" * 64,
      channel: "ui", reason: "Confirmed false positive", permission_decision: { "policy" => "allow" }
    )
    counter = Syrus::Metrics.counter(:syrus_workflow_outcome_overrides_consumed_total)
    tags = { kind: "implementation_grader", source: "ui" }
    events = []
    allow(Observability::EventSink).to receive(:append) { |event:, **| events << event }

    Current.set(operational_log_indexing_enabled: true) do
      expect { described_class.record_consumed(override) }.to change { counter.samples.to_h.fetch(tags, 0) }.by(1)
    end

    expect(events).to include(hash_including(
      "source" => "workflow_outcome_override", "message" => I18n.t("services.workflow_outcome_overrides.telemetry.message"),
      "job_id" => job.id, "workflow_id" => run.workflow.id, "context" => hash_including("outcome_override_id" => override.id.to_s)
    ))
    chunk = run.job_logs.where(kind: "workflow_outcome_override").sole.chunk
    expect(chunk).to include("failed, overridden", "rspec", ToolPayloadRedactor::REDACTED)
    expect(chunk).not_to include(exposed_token)
    expect(chunk.lines.size).to eq(1)
  end
end
