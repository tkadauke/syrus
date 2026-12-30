require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::DropTool do
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  it "has the expected tool name" do
    expect(described_class.tool_name).to eq("browser_drop")
  end

  it "requires target" do
    expect(described_class.input_schema_value.to_h[:required]).to eq([ "target" ])
  end

  it "forwards element, target, and paths to the upstream browser_drop tool" do
    described_class.call(
      element: "Bug report drop zone", target: "e9", paths: [ "/tmp/screenshot.png" ], server_context: ctx
    )

    expect(client).to have_received(:call_tool).with(
      name: "browser_drop",
      arguments: { "element" => "Bug report drop zone", "target" => "e9", "paths" => [ "/tmp/screenshot.png" ] }
    )
  end

  it "forwards data instead of paths when dropping MIME-typed data" do
    described_class.call(target: "e9", data: { "text/plain" => "hello" }, server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_drop", arguments: { "target" => "e9", "data" => { "text/plain" => "hello" } }
    )
  end

  it "accepts legacy ref as a target alias" do
    described_class.call(ref: "e9", paths: [ "/tmp/screenshot.png" ], server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_drop", arguments: { "target" => "e9", "paths" => [ "/tmp/screenshot.png" ] }
    )
  end

  it "rejects missing snapshot targets before calling the upstream browser" do
    response = described_class.call(paths: [ "/tmp/screenshot.png" ], server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires target")
    expect(client).not_to have_received(:call_tool)
  end

  it "rejects a call with neither paths nor data before calling the upstream browser" do
    response = described_class.call(target: "e9", server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires at least one of paths or data")
    expect(client).not_to have_received(:call_tool)
  end
end
