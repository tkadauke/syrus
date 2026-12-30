require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::FileUploadTool do
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  it "has the expected tool name" do
    expect(described_class.tool_name).to eq("browser_file_upload")
  end

  it "has no required arguments, since omitting paths cancels the file chooser" do
    expect(described_class.input_schema_value.to_h[:required]).to eq([])
  end

  it "forwards paths to the upstream browser_file_upload tool" do
    described_class.call(paths: [ "/tmp/screenshot.png" ], server_context: ctx)

    expect(client).to have_received(:call_tool).with(
      name: "browser_file_upload", arguments: { "paths" => [ "/tmp/screenshot.png" ] }
    )
  end

  it "allows calling with no paths to cancel the file chooser" do
    described_class.call(server_context: ctx)

    expect(client).to have_received(:call_tool).with(name: "browser_file_upload", arguments: {})
  end
end
