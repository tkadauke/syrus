require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::ResizeTool do
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  it "declares the browser_resize tool name" do
    expect(described_class.tool_name).to eq("browser_resize")
  end

  it "requires width and height" do
    expect(described_class.input_schema_value.to_h[:required]).to match_array(%w[width height])
  end

  it "forwards width and height to the upstream browser_resize tool" do
    described_class.call(width: 390, height: 844, server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_resize", arguments: { "width" => 390, "height" => 844 }
    )
  end

  it "rejects a call missing width without touching the upstream browser" do
    response = described_class.call(height: 844, server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires width")
    expect(client).not_to have_received(:call_tool)
  end

  it "rejects a call missing height without touching the upstream browser" do
    response = described_class.call(width: 390, server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires height")
    expect(client).not_to have_received(:call_tool)
  end

  {
    "zero" => 0, "negative" => -1, "fractional" => 390.5,
    "malformed" => "390", "extreme" => 10_001
  }.each do |label, width|
    it "rejects a #{label} dimension without touching the upstream browser" do
      response = described_class.call(width: width, height: 844, server_context: ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("width must be an integer between 1 and 10000")
      expect(client).not_to have_received(:call_tool)
    end
  end
end
