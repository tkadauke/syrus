require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::EvaluateTool do
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  it "has the expected tool name" do
    expect(described_class.tool_name).to eq("browser_evaluate")
  end

  it "requires function" do
    expect(described_class.input_schema_value.to_h[:required]).to eq([ "function" ])
  end

  it "forwards element, target, and function to the upstream browser_evaluate tool" do
    described_class.call(element: "Drop zone", target: "e7", function: "(el) => el.click()", server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_evaluate",
      arguments: { "element" => "Drop zone", "target" => "e7", "function" => "(el) => el.click()" }
    )
  end

  it "accepts legacy ref as a target alias" do
    described_class.call(element: "Drop zone", ref: "e7", function: "(el) => el.click()", server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_evaluate",
      arguments: { "element" => "Drop zone", "target" => "e7", "function" => "(el) => el.click()" }
    )
  end

  it "allows evaluating without a target, for page-scoped functions" do
    described_class.call(function: "() => document.title", server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_evaluate", arguments: { "function" => "() => document.title" }
    )
  end

  it "rejects a call missing function without touching the upstream browser" do
    response = described_class.call(target: "e7", server_context: ctx)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("requires function")
    expect(client).not_to have_received(:call_tool)
  end
end
