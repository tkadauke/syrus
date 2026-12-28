require "rails_helper"

RSpec.describe ReviewEvidence::Capture do
  let(:job) { Factories.job }
  let(:step) { job.latest_workflow.steps.find_by!(kind: "implement") }
  let(:run) do
    step.runs.create!(job: job, trigger_kind: "initial", agent_provider: "codex", model: "gpt-pinned")
  end

  it "freezes lineage, provider selection, revisions, diff, and policy versions" do
    allow(ReviewEvidence::CanonicalDiff).to receive(:resolve).and_return("a" * 40)
    allow(ReviewEvidence::CanonicalDiff).to receive(:snapshot).and_return(head_sha: "b" * 40, sha256: "c" * 64)

    evidence = described_class.call(
      run: run, workspace_path: "/workspace", review_kind: "security",
      base_ref: "origin/main", checklist: ["authorization", "secrets"]
    )

    expect(evidence).to have_attributes(
      run_id: run.id, workflow_id: run.workflow_id, step_id: run.step_id,
      provider: "codex", model: "gpt-pinned", review_kind: "security",
      reviewed_base_sha: "a" * 40, reviewed_head_sha: "b" * 40,
      canonical_diff_sha256: "c" * 64, state: "pending"
    )
    expect(evidence.checklist_version).to eq(Digest::SHA256.hexdigest('["authorization","secrets"]'))
  end

  it "pins the workflow model on the Run before capturing evidence" do
    run.update!(model: nil)
    run.workflow.update!(model: "gpt-workflow-default")
    allow(ReviewEvidence::CanonicalDiff).to receive(:resolve).and_return("a" * 40)
    allow(ReviewEvidence::CanonicalDiff).to receive(:snapshot).and_return(head_sha: "b" * 40, sha256: "c" * 64)

    evidence = described_class.call(
      run: run, workspace_path: "/workspace", review_kind: "adversarial", base_ref: "origin/main"
    )

    expect(run.reload.model).to eq("gpt-workflow-default")
    expect(evidence.model).to eq("gpt-workflow-default")
  end

  it "pins the routed reviewer identity alongside provider and model" do
    reviewer = Factories.user
    step.update!(details: { "reviewer_target" => {
      "type" => "coworker", "reference" => "opaque", "display" => { "name" => "Maya" },
      "record_type" => "User", "record_id" => reviewer.id
    } })
    allow(ReviewEvidence::CanonicalDiff).to receive(:resolve).and_return("a" * 40)
    allow(ReviewEvidence::CanonicalDiff).to receive(:snapshot).and_return(head_sha: "b" * 40, sha256: "c" * 64)
    target_provider = class_double("ReviewerTargetProvider", target_type: "coworker")
    allow(target_provider).to receive(:available?).and_return(true)
    allow(target_provider).to receive(:resolve).and_return(
      type: "coworker", reference: "opaque", display: { "name" => "Maya" }, record: reviewer
    )
    allow(target_provider).to receive(:audit_snapshot).and_return(name: "Maya")
    allow(target_provider).to receive(:uniqueness_key).and_return("coworker:opaque")
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).with(:reviewer_target_providers).and_return([ target_provider ])

    evidence = described_class.call(
      run: run, workspace_path: "/workspace", review_kind: "adversarial", base_ref: "origin/main"
    )

    expect(evidence.reviewer).to be_nil
    expect(evidence).to have_attributes(
      provider: "codex", model: "gpt-pinned",
      target_envelope: include("type" => "coworker", "reference" => "opaque"),
      target_snapshot: include("type" => "coworker", "reference" => "opaque", "display" => { "name" => "Maya" })
    )
  end

  # Nothing pinned the reviewer's model, so it runs the account's default:
  # capture invents none, and the CLI's report fills it in once, afterwards.
  it "leaves the model for the CLI to report when nothing pinned one" do
    run.update!(model: nil)
    run.workflow.update!(model: nil)
    provider = class_double(AgentProviders::Base, resolve_model: nil)
    allow(AgentProviders).to receive(:for).with("codex").and_return(provider)
    allow(ReviewEvidence::CanonicalDiff).to receive(:resolve).and_return("a" * 40)
    allow(ReviewEvidence::CanonicalDiff).to receive(:snapshot).and_return(head_sha: "b" * 40, sha256: "c" * 64)

    evidence = described_class.call(
      run: run, workspace_path: "/workspace", review_kind: "adversarial", base_ref: "origin/main"
    )

    expect(evidence.model).to be_nil
    expect(run.reload.model).to be_nil

    Runs::ReportedModel.record!(run, "gpt-6.3-astra")
    expect(evidence.reload.model).to eq("gpt-6.3-astra")
    expect(run.reload.model).to eq("gpt-6.3-astra")

    Runs::ReportedModel.record!(run, "gpt-other")
    expect(evidence.reload.model).to eq("gpt-6.3-astra")
    expect { evidence.update!(model: "gpt-other") }.to raise_error(ActiveRecord::RecordInvalid)
  end
end
