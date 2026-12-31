require "rails_helper"

RSpec.describe SyrusMcp::SubmitArtifactTool do
  let_it_be(:run) { Factories.job.initial_run }

  def call(type: "rails_schema_erd", title: "Schema ERD", payload: { "tables" => 3 }, server_context: { run: run })
    described_class.call(type: type, title: title, payload: payload, server_context: server_context)
  end

  it "accepts a run_id-only sidecar context" do
    described_class.call(
      type: "rails_schema_erd",
      title: "Schema ERD",
      payload: { "tables" => 3 },
      server_context: { run_id: run.id }
    )

    entries = run.workflow.reload.artifact("typed_artifacts")
    expect(entries.size).to eq(1)
    expect(entries.first).to include("type" => "rails_schema_erd", "title" => "Schema ERD")
  end

  it "appends a typed artifact entry to the workflow" do
    response = call

    entries = run.workflow.reload.artifact("typed_artifacts")
    expect(entries.size).to eq(1)
    expect(entries.first).to include(
      "type"    => "rails_schema_erd",
      "title"   => "Schema ERD",
      "payload" => { "tables" => 3 }
    )
    expect(entries.first["created_at"]).to be_present
    expect(JSON.parse(response.content.first[:text])).to include(
      "message" => "Saved.",
      "workflow_id" => run.workflow_id,
      "run_id" => run.id,
      "job_id" => run.job_id
    )
  end

  it "replaces an existing entry when called again with the same type" do
    call(payload: { "tables" => 3 })
    call(payload: { "tables" => 5 })

    entries = run.workflow.reload.artifact("typed_artifacts")
    expect(entries.size).to eq(1)
    expect(entries.first["payload"]).to eq({ "tables" => 5 })
  end

  it "accumulates entries with different types" do
    call(type: "rails_schema_erd",       title: "ERD",            payload: {})
    call(type: "rails_migration_diff",   title: "Migration Diff", payload: {})

    entries = run.workflow.reload.artifact("typed_artifacts")
    expect(entries.map { |e| e["type"] }).to contain_exactly("rails_schema_erd", "rails_migration_diff")
  end

  it "normalizes binary-tagged UTF-8 in type and title" do
    call(type: "rails_schema_erd".b, title: "Schema ERD".b)

    entries = run.workflow.reload.artifact("typed_artifacts")
    expect(entries.first["type"].encoding).to eq(Encoding::UTF_8)
    expect(entries.first["title"].encoding).to eq(Encoding::UTF_8)
  end

  it "rejects an empty type" do
    response = call(type: "  ")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("type is required")
    expect(run.workflow.reload.artifact("typed_artifacts")).to be_nil
  end

  it "rejects an empty title" do
    response = call(title: "  ")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("title is required")
    expect(run.workflow.reload.artifact("typed_artifacts")).to be_nil
  end

  it "rejects a non-object payload" do
    response = call(payload: "not a hash")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("payload must be an object")
    expect(run.workflow.reload.artifact("typed_artifacts")).to be_nil
  end

  it "stamps run_id/step_id/trigger_kind provenance even with no matching diff review version" do
    call

    entry = run.workflow.reload.artifact("typed_artifacts").first
    expect(entry).to include(
      "workflow_id"  => run.workflow_id,
      "run_id"       => run.id,
      "step_id"      => run.step_id,
      "trigger_kind" => run.workflow.trigger_kind
    )
    expect(entry.keys).not_to include("diff_review_version_id")
  end

  it "stamps base_sha/head_sha/diff_review_version_id from the matching diff review version" do
    version = DiffReviewVersion.create!(
      job: run.job, workflow: run.workflow, run: run, version_index: 1,
      base_sha: "base123", head_sha: "head456",
      source_key: "workflow:#{run.workflow_id}:run:#{run.id}",
      files_snapshot: [], metadata: {}
    )

    call

    entry = run.workflow.reload.artifact("typed_artifacts").first
    expect(entry).to include(
      "base_sha" => "base123",
      "head_sha" => "head456",
      "diff_review_version_id" => version.id
    )
  end

  it "writes a JobLog audit line" do
    call
    audit = run.job_logs.pluck(:chunk).grep(/\[mcp\] submit_artifact\b/).sole
    expect(audit).to include("[mcp] submit_artifact: \"rails_schema_erd\"")
  end

  it "exposes the expected tool name and required schema fields" do
    expect(described_class.tool_name).to eq("submit_artifact")
    expect(described_class.input_schema_value.to_h[:required]).to contain_exactly("type", "title", "payload")
  end
end
