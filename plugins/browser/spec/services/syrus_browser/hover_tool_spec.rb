require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::HoverTool do
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  it "has the expected tool name" do
    expect(described_class.tool_name).to eq("browser_hover")
  end

  it "requires target" do
    expect(described_class.input_schema_value.to_h[:required]).to eq([ "target" ])
  end

  it "forwards element and target to the upstream browser_hover tool" do
    described_class.call(element: "Slug link", target: "e5", server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_hover", arguments: { "element" => "Slug link", "target" => "e5" }
    )
  end

  it "accepts legacy ref as a target alias" do
    described_class.call(element: "Slug link", ref: "e5", server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_hover", arguments: { "element" => "Slug link", "target" => "e5" }
    )
  end

  it "rejects missing snapshot targets before calling the upstream browser" do
    response = described_class.call(element: "Slug link", server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires target")
    expect(response.content.first[:text]).to include("browser_snapshot")
    expect(client).not_to have_received(:call_tool)
  end
end
