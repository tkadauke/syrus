require "rails_helper"
require "base64"

RSpec.describe "Mcp::Tools workflow inspection tools", :full_chat_access do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::ListJobWorkflowsTool,
        Mcp::Tools::ReadWorkflowTool,
        Mcp::Tools::ReadRunTranscriptTool,
        Mcp::Tools::ListArtifactsTool,
        Mcp::Tools::ReadArtifactTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments)
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  def build_workflow(job, trigger_kind:, summary: nil, run_summary: nil, run_count: 1, created_at: Time.current)
    workflow = Workflow.create!(job: job, trigger_kind: trigger_kind, created_at: created_at, started_at: created_at)
    workflow.set_artifact!("summary", summary) if summary
    step = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded", started_at: created_at, finished_at: created_at + 1.minute)
    run_count.times do |index|
      step.runs.create!(
        job: job,
        trigger_kind: trigger_kind,
        state: "succeeded",
        agent_outcome: "success",
        agent_summary: run_summary || "run summary #{index}",
        agent_diff: "diff --git a/file b/file\n",
        cost_usd: BigDecimal("1.25"),
        started_at: created_at,
        finished_at: created_at + 1.minute
      )
    end
    workflow
  end

  describe "list_job_workflows" do
    it "returns a newest-first lightweight workflow index for a job" do
      job = Factories.job_with_run(repository: repository)
      job.workflows.update_all(created_at: 3.hours.ago)
      older = build_workflow(job, trigger_kind: "pr_comment", summary: "older summary", created_at: 2.hours.ago)
      newer = build_workflow(job, trigger_kind: "retry", run_summary: "newer run summary", run_count: 2, created_at: 1.hour.ago)

      response = call_tool("list_job_workflows", job_id: job.id)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload[:job_id]).to eq(job.id)
      ids = payload[:workflows].map { |workflow| workflow[:id] }
      expect(ids).to start_with(newer.id, older.id)
      expect(payload[:workflows].first).to include(
        trigger_kind: "retry",
        state: "queued",
        summary: "newer run summary",
        step_count: 1,
        run_count: 2,
        created_at: newer.created_at.iso8601
      )
    end

    it "lists jobs outside the chat repository when they belong to the chat user" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: user))

      response = call_tool("list_job_workflows", job_id: other_job.id)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload[:workflows].map { |workflow| workflow[:id] }).to include(other_job.latest_workflow.id)
    end

    it "allows an admin to list workflows for another user's job" do
      admin = Factories.user(admin: true)
      other_job = Factories.job_with_run(repository: Factories.repository(user: Factories.user))
      admin_session = ChatSession.create!(user: admin)
      admin_server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::ListJobWorkflowsTool ],
        server_context: { chat_session: admin_session }
      )

      raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "list_job_workflows", arguments: { job_id: other_job.id } } }.to_json)
      response = JSON.parse(raw, symbolize_names: true)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload[:workflows].map { |wf| wf[:id] }).to include(other_job.latest_workflow.id)
    end

    it "keeps a 200-run workflow listing bounded and avoids whole-row association sorts" do
      job = build_large_inspection_job(user: user, repository: repository)
      workflow = job.latest_workflow
      expected_step_count = workflow.steps.count
      expected_run_count = Run.joins(:step).where(steps: { workflow_id: workflow.id }).count

      queries = capture_inspection_sql do
        expect(wide_row_sort_statements do
          @large_workflow_response = call_tool("list_job_workflows", job_id: job.id)
        end).to be_empty
      end

      payload = response_payload(@large_workflow_response)
      expect(payload[:workflows].first).to include(
        step_count: expected_step_count,
        run_count: expected_run_count
      )
      # Leave headroom for fixed authorization and metadata reads while catching per-run queries.
      expect(queries.size).to be < 30
    end

    it "returns the underlying database error when workflow listing SQL fails" do
      job = Factories.job_with_run(repository: repository)
      allow(Mcp::Tools::ListJobWorkflowsTool).to receive(:workflow_index_for).and_raise(
        ActiveRecord::StatementInvalid, "Out of sort memory, consider increasing server sort buffer size"
      )

      response = call_tool("list_job_workflows", job_id: job.id)

      expect(response.dig(:result, :isError)).to be(true)
      expect(response_payload(response).dig(:error, :diagnostics, :database_message)).to eq(
        "Out of sort memory, consider increasing server sort buffer size"
      )
    end
  end

  describe "read_workflow" do
    it "returns workflow metadata with ordered steps and run summaries" do
      job = Factories.job_record(repository: repository)
      workflow = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "running", started_at: 30.minutes.ago)
      first = workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
      second = workflow.steps.create!(
        kind: "respond",
        position: 1,
        state: "running",
        started_at: 28.minutes.ago,
        details: { "capabilities" => { "os" => [ "macos" ] } }
      )
      first.runs.create!(job: job, trigger_kind: "pr_comment", state: "succeeded", agent_summary: "prepared", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
      second.runs.create!(job: job, trigger_kind: "pr_comment", state: "running", agent_outcome: "in_progress", agent_summary: "x" * 600, cost_usd: BigDecimal("0.5"), started_at: 28.minutes.ago)

      response = call_tool("read_workflow", workflow_id: workflow.id)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload[:workflow]).to include(id: workflow.id, job_id: job.id, trigger_kind: "pr_comment", state: "running", step_count: 2, run_count: 2)
      expect(payload[:workflow][:steps].map { |step| step[:kind] }).to eq(%w[prepare respond])
            expect(payload[:workflow][:steps].map { |step| step[:details] }).to all(be_nil)
      expect(payload[:workflow][:steps].last[:details_bytes]).to be_positive
      expect(payload[:workflow][:steps].last[:runs].first).to include(state: "running", agent_outcome: "in_progress", cost_usd: "0.5")
      expect(payload[:workflow][:steps].last[:runs].first[:agent_summary].length).to eq(500)
    end

    it "returns bounded repair-loop and stop summaries" do
      job = Factories.job_record(user:, repository:, state: "failed")
      workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
      workflow.set_artifact!(GraderLoopProgress::ARTIFACT_KEY, [
        { "loop_id" => "grade-loop", "iteration" => 2, "source_revision" => "source-sha",
          "repaired_revision" => "repair-sha", "failing_set" => [ "frontend assertion" ] }
      ])
      workflow.set_artifact!(GraderLoopProgress::STOP_ARTIFACT_KEY, {
        "reason" => GraderLoopProgress::NO_PROGRESS_REASON, "explanation" => "Failure set did not improve.",
        "failing_set" => [ "frontend assertion" ]
      })

      recovery = response_payload(call_tool("read_workflow", workflow_id: workflow.id)).dig(:workflow, :recovery)

      expect(recovery[:decision]).to include(
        outcome: "operator_needed", recommended_action: "operator_only",
        stop_reason: GraderLoopProgress::NO_PROGRESS_REASON
      )
      expect(recovery.dig(:repair_loops, :items)).to contain_exactly(include(loop_id: "grade-loop", repaired_revision: "repair-sha"))
      expect(recovery.dig(:repair_loops, :stop)).to include(reason: GraderLoopProgress::NO_PROGRESS_REASON)
    end

    it "returns step details only for the requested step or with include_details" do
      job = Factories.job_record(repository: repository)
      workflow = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "running", started_at: 1.minute.ago)
      first = workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded", details: { "output" => "first" })
      second = workflow.steps.create!(kind: "respond", position: 1, state: "running", details: { "output" => "second" })

      one = response_payload(call_tool("read_workflow", workflow_id: workflow.id, step_id: second.id))
      expect(one[:workflow][:steps].map { |step| step[:details] }).to eq([ nil, { output: "second" } ])

      all = response_payload(call_tool("read_workflow", workflow_id: workflow.id, include_details: true))
      expect(all[:workflow][:steps].map { |step| step[:details] }).to eq([ { output: "first" }, { output: "second" } ])
      expect(first.id).not_to eq(second.id)
    end

    it "reads workflows outside the chat repository when they belong to the chat user" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: user))
      workflow = other_job.latest_workflow

      response = call_tool("read_workflow", workflow_id: workflow.id)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload[:workflow]).to include(id: workflow.id, job_id: other_job.id)
    end
  end

  describe "read_run_transcript" do
    it "returns paginated transcript chunks without the agent diff" do
      job = Factories.job_with_run(repository: repository)
      run = job.initial_run
      run.update!(agent_outcome: "success", agent_summary: "changed the code",
        agent_diff: "full diff é\n" * 20, step_agent_diff: "step diff é\n",
        base_sha: "base-sha", head_sha: "head-sha")
      5.times { |index| run.job_logs.create!(sequence: index, kind: "stdout", chunk: "chunk-#{index}") }

      response = call_tool("read_run_transcript", run_id: run.id, page: 2, per: 2)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload).to include(run_id: run.id, run_state: run.state, agent_outcome: "success", agent_summary: "changed the code", total_chunks: 5, page: 2, per: 2, total_pages: 3)
      expect(payload).not_to include(:agent_diff)
      expect(payload[:agent_diff_bytes]).to eq(("full diff é\n" * 20).bytesize)
      expect(payload).to include(
        step_agent_diff_bytes: "step diff é\n".bytesize,
        base_sha: "base-sha", head_sha: "head-sha"
      )
      expect(payload[:chunks]).to eq([
        { sequence: 2, kind: "stdout", chunk: "chunk-2" },
        { sequence: 3, kind: "stdout", chunk: "chunk-3" }
      ])
    end

    it "stays small for a run with a large stored diff" do
      run = Factories.job_with_run(repository: repository).initial_run
      run.update!(agent_diff: "x" * 2.megabytes)

      response = call_tool("read_run_transcript", run_id: run.id)

      expect(response.to_json.bytesize).to be < 5.kilobytes
      expect(response_payload(response)[:agent_diff_bytes]).to eq(2.megabytes)
    end

    it "reads runs outside the chat repository when they belong to the chat user" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: user))

      response = call_tool("read_run_transcript", run_id: other_job.initial_run.id, per: 500)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload).to include(run_id: other_job.initial_run.id, per: 200)
    end

    it "caps per-page size at 200 chunks" do
      job = Factories.job_with_run(repository: repository)
      run = job.initial_run

      response = call_tool("read_run_transcript", run_id: run.id, page: 0, per: 500)
      payload = response_payload(response)

      expect(payload).to include(page: 1, per: 200)
    end
  end

  describe "list_artifacts and read_artifact" do
    let(:png_bytes) { "\x89PNG\r\n\x1a\n".b }
    let(:png_base64) { Base64.strict_encode64(png_bytes) }

    def submit_screenshot(run, type: "visual_review_screenshot", title: "Homepage after fix")
      SyrusMcp::SubmitVisualArtifactTool.call(
        type: type, title: title, image_base64: png_base64, server_context: { run: run }
      )
      run.workflow.reload.artifact("typed_artifacts").first["type"]
    end

    it "lists a visual artifact submitted by a workflow run" do
      job = Factories.job_with_run(repository: repository)
      run = job.initial_run
      submit_screenshot(run)

      response = call_tool("list_artifacts", workflow_id: run.workflow_id)
      payload = response_payload(response)

      expect(response[:result][:isError]).to be_falsey
      expect(payload[:job_id]).to eq(job.id)
      expect(payload[:artifacts].size).to eq(1)
      expect(payload[:artifacts].first).to include(title: "Homepage after fix", content_type: "image/png")
    end

    it "reads a visual artifact back as image content" do
      job = Factories.job_with_run(repository: repository)
      run = job.initial_run
      stored_type = submit_screenshot(run)

      response = call_tool("read_artifact", workflow_id: run.workflow_id, type: stored_type)

      expect(response[:result][:isError]).to be_falsey
      content = response[:result][:content].first
      expect(content[:type]).to eq("image")
      expect(content[:mimeType]).to eq("image/png")
      expect(Base64.strict_decode64(content[:data])).to eq(png_bytes)
    end

    it "lists and reads artifacts on workflows outside the chat repository when they belong to the chat user" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: user))
      other_run = other_job.initial_run
      stored_type = submit_screenshot(other_run)

      list_response = call_tool("list_artifacts", workflow_id: other_run.workflow_id)
      expect(list_response[:result][:isError]).to be_falsey
      expect(response_payload(list_response)[:artifacts].size).to eq(1)

      read_response = call_tool("read_artifact", workflow_id: other_run.workflow_id, type: stored_type)
      expect(read_response[:result][:isError]).to be_falsey
    end

    it "returns an error for an artifact type that was never submitted" do
      job = Factories.job_with_run(repository: repository)
      run = job.initial_run

      response = call_tool("read_artifact", workflow_id: run.workflow_id, type: "no_such_type")

      expect(response[:result][:isError]).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("no image artifact found")
    end
  end
end
