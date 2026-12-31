require "rails_helper"

RSpec.describe "API: /api/v1/admin/flow_export", type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:admin_token) { admin.generate_api_token! }
  def auth = { "Authorization" => "Bearer #{admin_token}" }
  def body = JSON.parse(response.body)
  def rows_as_hashes = body.fetch("rows").map { |row| body.fetch("columns").zip(row).to_h }

  def export(dataset, **params)
    get "/api/v1/admin/flow_export/#{dataset}", params: params, headers: auth
  end

  # Job state transitions are the exported source data, so the spec writes
  # them as the AASM callback would record them.
  def transition!(job, from, to, at)
    StateTransition.create!(subject: job, from_state: from, to_state: to, source: "aasm", created_at: at)
  end

  it "401s without a token" do
    get "/api/v1/admin/flow_export/jobs", params: { after: 0, before: 10 }
    expect(response).to have_http_status(:unauthorized)
  end

  it "403s for a non-admin token" do
    admin # the first user of an instance is its admin
    member = Factories.user(admin: false)
    get "/api/v1/admin/flow_export/jobs", params: { after: 0, before: 10 },
                                          headers: { "Authorization" => "Bearer #{member.generate_api_token!}" }
    expect(response).to have_http_status(:forbidden)
  end

  it "rejects an unknown dataset" do
    export("prompts", after: 0, before: 10)
    expect(response).to have_http_status(:not_found)
    expect(body.dig("error", "code")).to eq("flow_export_dataset_unknown")
  end

  it "rejects missing, inverted, and oversized windows" do
    [ {}, { after: 10, before: 10 }, { after: -1, before: 5 }, { after: "x", before: 5 },
      { after: 0, before: Admin::FlowExport::DATASETS.dig("runs", :max_span) + 1 } ].each do |window|
      export("runs", **window)
      expect(response).to have_http_status(:bad_request), "expected #{window.inspect} to be rejected"
      expect(body.dig("error", "code")).to eq("flow_export_window_invalid")
    end
  end

  it "exports every repository with its full name" do
    repository = Factories.repository(owner: "acme", name: "widget")
    export("repositories")
    expect(response).to have_http_status(:ok)
    expect(body.fetch("rows")).to include([ repository.id, "acme/widget" ])
  end

  it "exports exactly the jobs inside the id window, with epoch times" do
    created = Time.utc(2026, 12, 1, 10, 0, 0)
    jobs = Array.new(3) { Factories.job_record(state: "closed", closure_reason: "pr_merged", created_at: created, finished_at: created + 3600) }
    first, middle, last = jobs.sort_by(&:id)

    export("jobs", after: first.id, before: middle.id)

    expect(response).to have_http_status(:ok)
    expect(rows_as_hashes.map { |row| row["id"] }).to eq([ middle.id ])
    expect(rows_as_hashes.first).to include(
      "repository_id" => middle.repository_id, "kind" => middle.kind, "state" => "closed",
      "closure_reason" => "pr_merged", "created_at" => created.to_i, "finished_at" => (created + 3600).to_i
    )
    expect(rows_as_hashes.map { |row| row["id"] }).not_to include(first.id, last.id)
  end

  describe "spans" do
    let(:t0) { Time.utc(2026, 12, 1, 9, 0, 0) }
    let(:job) { Factories.job_record(state: "closed", created_at: t0) }
    let!(:queued) { transition!(job, "triaging", "queued", t0 + 60) }
    let!(:running) { transition!(job, "queued", "running", t0 + 600) }
    let!(:closed) { transition!(job, "running", "closed", t0 + 4200) }

    it "turns each transition into the span it closes and the span it opens" do
      export("spans", after: queued.id - 1, before: closed.id)

      spans = rows_as_hashes.map { |row| row.values_at("state", "entered_at", "left_at", "opened_by") }
      expect(spans).to contain_exactly(
        [ "triaging", t0.to_i, (t0 + 60).to_i, 0 ],
        [ "queued", (t0 + 60).to_i, (t0 + 600).to_i, queued.id ],
        [ "queued", (t0 + 60).to_i, nil, queued.id ],
        [ "running", (t0 + 600).to_i, nil, running.id ],
        [ "running", (t0 + 600).to_i, (t0 + 4200).to_i, running.id ]
      )
      expect(rows_as_hashes).to all(include("job_id" => job.id, "repository_id" => job.repository_id))
    end

    it "starts a window's first span at the job's latest earlier transition" do
      export("spans", after: queued.id, before: running.id)

      expect(rows_as_hashes.map { |row| row.values_at("state", "entered_at", "left_at") }).to contain_exactly(
        [ "queued", (t0 + 60).to_i, (t0 + 600).to_i ],
        [ "running", (t0 + 600).to_i, nil ]
      )
    end

    # Regression: a move recorded twice by concurrent writers carries a stale
    # from_state; the second row must close the span the first one opened.
    it "closes the span the previous transition opened even when from_state is stale" do
      blocked = Factories.job_record(state: "closed", created_at: t0)
      to_blocked = transition!(blocked, "triaging", "blocked_by_epic", t0 + 5)
      transition!(blocked, "blocked_by_epic", "queued", t0 + 10)
      duplicate = transition!(blocked, "blocked_by_epic", "queued", t0 + 20)
      transition!(blocked, "queued", "running", t0 + 50)

      export("spans", after: to_blocked.id - 1, before: duplicate.id + 1)

      spans = rows_as_hashes.select { |row| row["job_id"] == blocked.id }
      open_spans = spans.group_by { |row| row.values_at("state", "entered_at") }
        .select { |_key, rows| rows.none? { |row| row["left_at"] } }.keys
      expect(open_spans).to eq([ [ "running", (t0 + 50).to_i ] ])
      expect(spans.select { |row| row["state"] == "queued" && row["left_at"] }.map { |row| row.values_at("entered_at", "left_at") })
        .to contain_exactly([ (t0 + 10).to_i, (t0 + 20).to_i ], [ (t0 + 20).to_i, (t0 + 50).to_i ])
    end

    it "ignores transitions of other subjects" do
      run = Factories.job_with_run.runs.first
      other = StateTransition.create!(subject: run, from_state: "queued", to_state: "running", source: "aasm")

      export("spans", after: other.id - 1, before: other.id)

      expect(body.fetch("rows")).to eq([])
    end
  end

  it "exports runs with their step, grader name, timing and agent flag" do
    started = Time.utc(2026, 12, 2, 12, 0, 0)
    job = Factories.job_with_run(
      step_attrs: { kind: "grader", iteration: 2, details: { "name" => "rspec" } },
      run_attrs: { trigger_kind: "merge_train", state: "failed" }
    )
    run = job.runs.first
    run.update_columns(created_at: started - 30, started_at: started, finished_at: started + 95)
    agent_job = Factories.job_with_run(run_attrs: { state: "succeeded" })
    agent_run = agent_job.runs.first
    agent_run.update_columns(input_tokens: 10, agent_turns: 2)

    export("runs", after: [ run.id, agent_run.id ].min - 1, before: [ run.id, agent_run.id ].max)

    by_id = rows_as_hashes.index_by { |row| row["id"] }
    expect(by_id.fetch(run.id)).to include(
      "job_id" => job.id, "repository_id" => job.repository_id, "workflow_id" => run.step.workflow_id,
      "step_kind" => "grader", "trigger_kind" => "merge_train", "iteration" => 2, "state" => "failed",
      "created_at" => (started - 30).to_i, "started_at" => started.to_i, "finished_at" => (started + 95).to_i,
      "agent" => 0, "name" => "rspec"
    )
    expect(by_id.fetch(agent_run.id)).to include("agent" => 1, "step_kind" => "implement")
  end
end
