require "rails_helper"

RSpec.describe Steps::Base do
  let_it_be(:job) { Factories.job_with_run(step_attrs: { kind: "manual" }, run_attrs: { state: "running", prompt: "Inspect state" }) }
  let_it_be(:run) { job.runs.sole }

  def run_tool
    handler = Steps::Manual.new(run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(run.step.workflow))
    allow(handler).to receive(:head_sha).and_return("base")
    allow(handler).to receive(:diff_against_default).and_return("")
    allow_any_instance_of(AgentProviders.for(run.agent_provider)).to receive(:run) do |_, log_sink:, **|
      log_sink.call("tool started", kind: "tool_call",
                    tool_name: "syrus-mcp-sidecar.read_live_state",
                    tool_input: { "detail" => "compact" },
                    tool_use_id: "call_1")
      yield if block_given?
      log_sink.call("tool finished", kind: "tool_result",
                    tool_result_content: { "ok" => true },
                    tool_result_error: false,
                    tool_use_id: "call_1")
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false, is_error: false,
                                  outcome: "success", final_text: "done", session_id: nil)
    end
    handler.call
  end

  def transcript
    run.job_logs.where(kind: %w[tool_call tool_result]).order(:sequence).pluck(:kind, :chunk)
  end

  it "records workflow MCP tool usage from the buffered agent log sink" do
    run_tool

    usage = McpToolUsage.where(run: run, tool_use_id: "call_1").sole
    expect(usage).to have_attributes(
      surface: "workflow",
      normalized_tool_name: "read_live_state",
      status: "completed",
      run_id: run.id,
      sidecar_mode: "stdio"
    )
    expect(transcript).to eq([ [ "tool_call", "tool started" ], [ "tool_result", "tool finished" ] ])
  end

  it "logs workflow transcript chunks when MCP usage lookup is unavailable" do
    outage = ActiveRecord::ConnectionNotEstablished.new("mysql unavailable")
    allow(Rails.logger).to receive(:warn).and_call_original

    run_tool do
      allow(McpToolUsage).to receive(:where).and_call_original
      allow(McpToolUsage).to receive(:where).with(run: run, tool_use_id: "call_1").and_raise(outage)
    end

    expect(transcript).to eq([ [ "tool_call", "tool started" ], [ "tool_result", "tool finished" ] ])
    expect(Rails.logger).to have_received(:warn).with(a_string_including(outage.class.name, outage.message))
  end
end
