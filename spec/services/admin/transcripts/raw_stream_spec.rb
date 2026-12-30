require "rails_helper"

RSpec.describe Admin::Transcripts::RawStream do
  it "reads transcript bytes in bounded chunks without materializing the column on the model" do
    run = Factories.job.initial_run
    transcript = ("é" * 40_000) + "\n"
    session = run.create_provider_session!(provider: "codex", session_id: "stream", transcript_jsonl: transcript)
    stream = described_class.new(session.id)

    expect(stream.bytesize).to eq(transcript.bytesize)
    expect(stream.each.to_a).to all(satisfy { |chunk| chunk.bytesize <= described_class::CHUNK_BYTES })
    expect(stream.each.to_a.join).to eq(transcript)
  end

  it "correlates out-of-order calls across chunks without exposing an unterminated final record" do
    allow(Syrus::PluginRegistry).to receive(:private_transcript_tools).and_return(Set["sensitive_read"])
    run = Factories.job.initial_run
    normal = { type: "response_item", payload: { type: "function_call", name: "ordinary", call_id: "ok", arguments: "{}" } }.to_json
    transcript = [
      { type: "response_item", payload: { type: "function_call_output", call_id: "a", output: "é" * 80_000 } }.to_json,
      normal,
      { type: "response_item", payload: { type: "function_call", namespace: "mcp__server__", name: "sensitive_read",
        call_id: "a", arguments: "private" } }.to_json
    ].join("\n")
    session = run.create_provider_session!(provider: "codex", session_id: "stream", transcript_jsonl: transcript)
    stream = described_class.new(session.id)
    expected = described_class::MARKER + normal + "\n" + described_class::MARKER
    expect(stream.bytesize).to eq(expected.bytesize)
    expect(stream.each.to_a.join).to eq(expected)
  end

  it "protects an ID-only result when the display parser skips a valid JSON record containing its call" do
    allow(Syrus::PluginRegistry).to receive(:private_transcript_tools).and_return(Set["sensitive_read"])
    run = Factories.job.initial_run
    transcript = [
      { type: "assistant", message: { content: [
        nil, { type: "tool_use", name: "mcp__server__sensitive_read", id: "hidden", input: { body: "private draft" } }
      ] } },
      { type: "user", message: { content: [
        { type: "tool_result", tool_use_id: "hidden", content: "private revision" }
      ] } },
      { type: "assistant", message: { content: [ { type: "text", text: "public note" } ] } }
    ].map(&:to_json).join("\n")
    session = run.create_provider_session!(provider: "claude", session_id: "skipped", transcript_jsonl: transcript)
    payload = Admin::Transcripts::Payload.new(params: {})
    result = payload.show(run.id).fetch(:events).find { |event| event[:kind] == "tool_result" }
    stream = described_class.new(session.id)
    expected = described_class::MARKER * 2 + transcript.lines.last

    aggregate_failures do
      expect(result.dig(:data, :content)).to eq("[redacted]")
      expect(payload.event(run.id, result.fetch(:index)).dig(:data, :content)).to eq("[redacted]")
      expect(stream.each.to_a.join).to eq(expected)
      expect(stream.bytesize).to eq(expected.bytesize)
    end
  end

  it "filters both sides of a call even if the provider emits no display events" do
    allow(Syrus::PluginRegistry).to receive(:private_transcript_tools).and_return(Set["sensitive_read"])
    allow_any_instance_of(ClaudeTranscript).to receive(:parse_record).and_return([])
    run = Factories.job.initial_run
    transcript = [
      { type: "user", message: { content: [ { type: "tool_result", tool_use_id: "a", content: "private" } ] } },
      { type: "assistant", message: { content: [ { type: "tool_use", name: "sensitive_read", id: "a" } ] } }
    ].map(&:to_json).join("\n")
    session = run.create_provider_session!(provider: "claude", session_id: "unavailable", transcript_jsonl: transcript)

    expect(described_class.new(session.id).each.to_a.join).to eq(described_class::MARKER * 2)
  end

  it "withholds ambiguous exports instead of streaming fragments of a private record" do
    allow(Syrus::PluginRegistry).to receive(:private_transcript_tools).and_return(Set["sensitive_read"])
    run = Factories.job.initial_run
    transcript = JSON.pretty_generate(events: [ { type: "tool_call", name: "sensitive_read", input: "private" } ])
    session = run.create_provider_session!(provider: "codex", session_id: "export", transcript_jsonl: transcript)
    stream = described_class.new(session.id)
    expect(stream.each.to_a.join).to eq(described_class::MARKER)
    expect(stream.bytesize).to eq(described_class::MARKER.bytesize)
  end

  it "withholds the entire download when a potentially private record exceeds the parsing budget" do
    allow(Syrus::PluginRegistry).to receive(:private_transcript_tools).and_return(Set["sensitive_read"])
    stub_const("AgentInvocation::MAX_EVENT_BYTES", 80)
    run = Factories.job.initial_run
    transcript = [
      { type: "response_item", payload: { type: "function_call_output", call_id: "a", output: "personal" } },
      { type: "response_item", payload: { type: "function_call", name: "sensitive_read", call_id: "a" } }
    ].map(&:to_json).join("\n")
    session = run.create_provider_session!(provider: "codex", session_id: "oversized", transcript_jsonl: transcript)
    stream = described_class.new(session.id)
    expect(stream.bytesize).to eq(described_class::MARKER.bytesize)
    expect(stream.each.to_a).to eq([ described_class::MARKER ])
  end

  it "filters opaque lifecycle records and their linked results even with escaped tool names" do
    allow(Syrus::PluginRegistry).to receive(:private_transcript_tools).and_return(Set["sensitive_read"])
    run = Factories.job.initial_run
    transcript = [
      { type: "event_msg", payload: { type: "mcp_tool_call_begin", call_id: "a",
        invocation: { tool: "sensitive_read", arguments: "private input" } } },
      { type: "response_item", payload: { type: "function_call_output", call_id: "a", output: "private result" } }
    ].map(&:to_json).join("\n").sub("sensitive_read", 'sensitive\u005fread')
    session = run.create_provider_session!(provider: "codex", session_id: "escaped", transcript_jsonl: transcript)
    expect(described_class.new(session.id).each.to_a.join).to eq(described_class::MARKER * 2)
    expect(Admin::Transcripts::Payload.new(params: {}).show(run.id).to_json).not_to include("private")
  end
end
