require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::McpToolSet do
  let(:tool_set) { described_class.new }
  let(:run) { Factories.job_with_run.runs.sole }
  include_context "browser MCP transport"
  let(:ctx) { { run_id: run.id } }

  before do
    SyrusBrowser::SnapshotFreshness.reset!
  end

  describe ".tool_definitions" do
    subject(:defs) { described_class.tool_definitions }

    it "exposes the granular browser tools, including native keyboard input" do
      names = defs.map { |d| d[:name] }
      expect(names).to eq(names.uniq)
      expect(names).to include(
        "browser_navigate", "browser_click", "browser_fill", "browser_hover", "browser_press_key", "browser_snapshot",
        "browser_screenshot", "browser_wait_for", "browser_resize", "browser_emulate", "browser_evaluate",
        "browser_file_upload", "browser_drop", "browser_drag", "browser_close"
      )
    end

    it "every definition has a non-empty description" do
      defs.each { |d| expect(d[:description]).to be_present }
    end

    it "browser_navigate requires url" do
      navigate = defs.find { |d| d[:name] == "browser_navigate" }
      expect(navigate[:input_schema][:required]).to include("url")
    end

    it "browser_click and browser_fill require target" do
      click = defs.find { |d| d[:name] == "browser_click" }
      fill = defs.find { |d| d[:name] == "browser_fill" }
      expect(click[:input_schema][:required]).to eq([ "target" ])
      expect(fill[:input_schema][:required]).to contain_exactly("target", "text")
    end

    it "classifies viewport changes as interactions rather than observations" do
      %w[browser_resize browser_emulate].each do |name|
        definition = defs.find { |entry| entry[:name] == name }
        expect(definition.fetch(:capability_descriptor).capability).to eq("browser.interact@v1")
      end
    end
  end

  describe ".available_for?" do
    it "returns true for any repository" do
      expect(described_class.available_for?(Factories.repository)).to be true
    end
  end

  describe ".snapshot_token_current?" do
    it "checks freshness in the browser session resolved from core context" do
      token = SyrusBrowser::SnapshotFreshness.record("run:#{run.id}")

      expect(described_class.snapshot_token_current?(server_context: ctx, token: token)).to be(true)
      expect(described_class.snapshot_token_current?(server_context: ctx, token: "stale-token")).to be(false)
    end
  end

  describe ".available_for_context?" do
    let(:job) { Factories.job_with_run(step_attrs: { kind: "visual_review" }) }
    let(:visual_run) { job.runs.sole }

    it "keeps browser tools for legacy and browser runtime reviews" do
      context = McpToolContext.from_run(visual_run)
      expect(described_class.available_for_context?(context)).to be true

      RuntimeSession.create!(
        repository: job.repository, job: job, workflow: visual_run.workflow, run: visual_run,
        workspace_ref: "/workspace", provider_key: "browser", display_name: "Browser", state: "running"
      )
      expect(described_class.available_for_context?(context)).to be true
    end

    it "hides browser DOM tools from terminal-only reviews" do
      RuntimeSession.create!(
        repository: job.repository, job: job, workflow: visual_run.workflow, run: visual_run,
        workspace_ref: "/workspace", provider_key: "cli_tui", display_name: "Terminal", state: "running"
      )

      expect(described_class.available_for_context?(McpToolContext.from_run(visual_run))).to be false
    end

    it "keeps browser tools when a mixed-target review also has a browser session" do
      %w[cli_tui browser].each do |provider_key|
        RuntimeSession.create!(
          repository: job.repository, job: job, workflow: visual_run.workflow, run: visual_run,
          workspace_ref: "/workspace/#{provider_key}", provider_key: provider_key,
          display_name: provider_key, state: "running"
        )
      end

      expect(described_class.available_for_context?(McpToolContext.from_run(visual_run))).to be true
    end
  end

  describe "#handle browser_navigate" do
    it "blocks navigation to a non-loopback URL without touching the browser session" do
      response = tool_set.handle("browser_navigate", { "url" => "http://evil.example.com" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to match(/blocked/i)
      expect(client).not_to have_received(:call_tool)
    end

    it "returns an error when url is missing" do
      response = tool_set.handle("browser_navigate", {}, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to match(/url is required/)
    end

    it "forwards a loopback navigate to the upstream browser_navigate tool" do
      allow(client).to receive(:call_tool).and_return(
        { "result" => { "content" => [ { "type" => "text", "text" => "navigated" } ] } }
      )

      response = tool_set.handle("browser_navigate", { "url" => "http://127.0.0.1:3001/dashboard" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_navigate", arguments: { "url" => "http://127.0.0.1:3001/dashboard" }
      ).at_least(:once)
      expect(response).not_to be_error
      expect(response.content.first[:text]).to eq("navigated")
    end

    it "allows navigation to localhost" do
      tool_set.handle("browser_navigate", { "url" => "http://localhost:3001" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_navigate", arguments: { "url" => "http://localhost:3001" }
      ).at_least(:once)
    end
  end

  describe "#handle browser_snapshot" do
    it "forwards to the upstream browser_snapshot tool with no arguments" do
      tool_set.handle("browser_snapshot", {}, ctx)

      expect(client).to have_received(:call_tool).with(name: "browser_snapshot", arguments: {})
    end

    it "returns a freshness token and invalidates it after a viewport change" do
      response = tool_set.handle("browser_snapshot", {}, ctx)
      token = response.content.last.fetch(:text).match(/snapshot-\d+-[0-9a-f]+/).to_s
      expect(SyrusBrowser::SnapshotFreshness.current?("run:#{run.id}", token)).to be(true)

      tool_set.handle("browser_resize", { "width" => 390, "height" => 844 }, ctx)
      expect(SyrusBrowser::SnapshotFreshness.current?("run:#{run.id}", token)).to be(false)
    end
  end

  describe "#handle browser_click" do
    it "forwards element and target to the upstream browser_click tool" do
      tool_set.handle("browser_click", { "element" => "Submit button", "target" => "e3" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_click", arguments: { "element" => "Submit button", "target" => "e3" }
      )
    end

    it "accepts legacy ref as a target alias" do
      tool_set.handle("browser_click", { "element" => "Submit button", "ref" => "e3" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_click", arguments: { "element" => "Submit button", "target" => "e3" }
      )
    end

    it "rejects missing snapshot targets before calling the upstream browser" do
      response = tool_set.handle("browser_click", { "element" => "Submit button" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires target")
      expect(response.content.first[:text]).to include("browser_snapshot")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_hover" do
    it "forwards element and target to the upstream browser_hover tool" do
      tool_set.handle("browser_hover", { "element" => "Slug link", "target" => "e5" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_hover", arguments: { "element" => "Slug link", "target" => "e5" }
      )
    end

    it "accepts legacy ref as a target alias" do
      tool_set.handle("browser_hover", { "element" => "Slug link", "ref" => "e5" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_hover", arguments: { "element" => "Slug link", "target" => "e5" }
      )
    end

    it "rejects missing snapshot targets before calling the upstream browser" do
      response = tool_set.handle("browser_hover", { "element" => "Slug link" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires target")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_fill" do
    it "maps to the upstream browser_type tool" do
      tool_set.handle("browser_fill", { "element" => "Email field", "target" => "e1", "text" => "a@b.com" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_type",
        arguments: { "element" => "Email field", "target" => "e1", "text" => "a@b.com" }
      )
    end

    it "accepts legacy ref as a target alias" do
      tool_set.handle("browser_fill", { "element" => "Email field", "ref" => "e1", "text" => "a@b.com" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_type",
        arguments: { "element" => "Email field", "target" => "e1", "text" => "a@b.com" }
      )
    end

    it "rejects blank text before calling the upstream browser" do
      response = tool_set.handle("browser_fill", { "element" => "Email field", "target" => "e1", "text" => "" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires text")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_screenshot" do
    it "maps to the upstream browser_take_screenshot tool and returns image content" do
      allow(client).to receive(:call_tool).and_return(
        { "result" => { "content" => [ { "type" => "image", "data" => "base64data", "mimeType" => "image/png" } ] } }
      )

      response = tool_set.handle("browser_screenshot", { "target" => "e2" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_take_screenshot", arguments: { "target" => "e2" }
      )
      expect(response.content.first[:type]).to eq("image")
      expect(response.content.first[:data]).to eq("base64data")
    end
  end

  describe "#handle browser_wait_for" do
    it "translates text_gone into the upstream camelCase textGone argument" do
      tool_set.handle("browser_wait_for", { "text_gone" => "Loading…" }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_wait_for", arguments: { "textGone" => "Loading…" }
      )
    end

    it "forwards text and time when given" do
      tool_set.handle("browser_wait_for", { "text" => "Done", "time" => 5 }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_wait_for", arguments: { "text" => "Done", "time" => 5 }
      )
    end
  end

  describe "#handle browser_resize" do
    it "forwards width and height to the upstream browser_resize tool" do
      tool_set.handle("browser_resize", { "width" => 390, "height" => 844 }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_resize", arguments: { "width" => 390, "height" => 844 }
      )
    end

    it "rejects a call missing height before calling the upstream browser" do
      response = tool_set.handle("browser_resize", { "width" => 390 }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires height")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_evaluate" do
    it "forwards element, target, and function to the upstream browser_evaluate tool" do
      tool_set.handle(
        "browser_evaluate",
        { "element" => "Drop zone", "target" => "e7", "function" => "(el) => el.click()" },
        ctx
      )

      expect(client).to have_received(:call_tool).with(
        name: "browser_evaluate",
        arguments: { "element" => "Drop zone", "target" => "e7", "function" => "(el) => el.click()" }
      )
    end

    it "rejects a call missing function before calling the upstream browser" do
      response = tool_set.handle("browser_evaluate", { "target" => "e7" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires function")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_file_upload" do
    it "forwards paths to the upstream browser_file_upload tool" do
      tool_set.handle("browser_file_upload", { "paths" => [ "/tmp/screenshot.png" ] }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_file_upload", arguments: { "paths" => [ "/tmp/screenshot.png" ] }
      )
    end

    it "allows calling with no paths to cancel the file chooser" do
      tool_set.handle("browser_file_upload", {}, ctx)

      expect(client).to have_received(:call_tool).with(name: "browser_file_upload", arguments: {})
    end
  end

  describe "#handle browser_drop" do
    it "forwards element, target, and paths to the upstream browser_drop tool" do
      tool_set.handle(
        "browser_drop",
        { "element" => "Bug report drop zone", "target" => "e9", "paths" => [ "/tmp/screenshot.png" ] },
        ctx
      )

      expect(client).to have_received(:call_tool).with(
        name: "browser_drop",
        arguments: { "element" => "Bug report drop zone", "target" => "e9", "paths" => [ "/tmp/screenshot.png" ] }
      )
    end

    it "accepts legacy ref as a target alias" do
      tool_set.handle("browser_drop", { "ref" => "e9", "paths" => [ "/tmp/screenshot.png" ] }, ctx)

      expect(client).to have_received(:call_tool).with(
        name: "browser_drop", arguments: { "target" => "e9", "paths" => [ "/tmp/screenshot.png" ] }
      )
    end

    it "rejects missing snapshot targets before calling the upstream browser" do
      response = tool_set.handle("browser_drop", { "paths" => [ "/tmp/screenshot.png" ] }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires target")
      expect(client).not_to have_received(:call_tool)
    end

    it "rejects a call with neither paths nor data before calling the upstream browser" do
      response = tool_set.handle("browser_drop", { "target" => "e9" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires at least one of paths or data")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_drag" do
    it "forwards start/end element and target to the upstream browser_drag tool" do
      tool_set.handle(
        "browser_drag",
        { "start_element" => "List item 1", "start_target" => "e1", "end_element" => "List item 3", "end_target" => "e3" },
        ctx
      )

      expect(client).to have_received(:call_tool).with(
        name: "browser_drag",
        arguments: {
          "startElement" => "List item 1", "startTarget" => "e1",
          "endElement" => "List item 3", "endTarget" => "e3"
        }
      )
    end

    it "rejects a call missing end_target before calling the upstream browser" do
      response = tool_set.handle("browser_drag", { "start_target" => "e1" }, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("requires end_target")
      expect(client).not_to have_received(:call_tool)
    end
  end

  describe "#handle browser_close" do
    it "kills the session for the run without calling the upstream server" do
      SyrusBrowser::SessionRegistry.fetch("run:#{run.id}")

      response = tool_set.handle("browser_close", {}, ctx)

      expect(transport).to have_received(:close)
      expect(client).not_to have_received(:call_tool)
      expect(response).not_to be_error
    end
  end

  describe "#handle unknown tool" do
    it "returns an error response" do
      response = tool_set.handle("no_such_tool", {}, ctx)
      expect(response).to be_error
    end
  end

  describe "error handling" do
    it "returns an error response when the upstream server raises" do
      allow(client).to receive(:call_tool).and_raise(MCP::Client::ServerError.new("boom", code: -1))

      response = tool_set.handle("browser_snapshot", {}, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to match(/boom/)
    end

    it "returns an error response for any other unexpected failure" do
      allow(client).to receive(:call_tool).and_raise(StandardError.new("kaboom"))

      response = tool_set.handle("browser_snapshot", {}, ctx)

      expect(response).to be_error
      expect(response.content.first[:text]).to match(/kaboom/)
    end
  end
end
