require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::DragTool do
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  it "has the expected tool name" do
    expect(described_class.tool_name).to eq("browser_drag")
  end

  it "requires start_target and end_target" do
    expect(described_class.input_schema_value.to_h[:required]).to match_array(%w[start_target end_target])
  end

  it "forwards start/end element and target to the upstream browser_drag tool" do
    described_class.call(
      start_element: "List item 1", start_target: "e1",
      end_element: "List item 3", end_target: "e3",
      server_context: ctx
    )

    expect(client).to have_received(:call_tool).with(
      name: "browser_drag",
      arguments: {
        "startElement" => "List item 1", "startTarget" => "e1",
        "endElement" => "List item 3", "endTarget" => "e3"
      }
    )
  end

  it "rejects a call missing start_target without touching the upstream browser" do
    response = described_class.call(end_target: "e3", server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires start_target")
    expect(client).not_to have_received(:call_tool)
  end

  it "rejects a call missing end_target without touching the upstream browser" do
    response = described_class.call(start_target: "e1", server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires end_target")
    expect(client).not_to have_received(:call_tool)
  end
end
