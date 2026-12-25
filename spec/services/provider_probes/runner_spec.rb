require "rails_helper"
require "open3"

RSpec.describe ProviderProbes::Runner do
  let(:user) { Factories.user }
  let(:probe) { ProviderProbe.request!(provider: "claude", worker_os: "linux", requested_by: user) }

  it "reports provider_error probe_unsupported for a provider that offers no probe" do
    klass = Class.new(AgentProviders::Base) do
      include Syrus::Plugin::AgentProvider

      def self.provider_key = "no_probe"
    end
    allow(AgentProviders).to receive(:for).with("claude").and_return(klass)
    allow(klass).to receive(:probe).and_return(nil)

    described_class.new(probe).call

    expect(probe.reload).to have_attributes(status: "completed", result: "provider_error", result_code: "probe_unsupported")
  end

  it "reports provider_error probe_crashed when the provider hook raises" do
    allow(AgentProviders::Claude).to receive(:probe).and_raise("boom")

    described_class.new(probe).call

    expect(probe.reload).to have_attributes(result: "provider_error", result_code: "probe_crashed")
    expect(probe.details).to eq("error_class" => "RuntimeError")
  end

  it "reports start_failed for a provider that is not installed" do
    probe.update!(provider: "uninstalled")

    described_class.new(probe).call

    expect(probe.reload).to have_attributes(result: "start_failed", result_code: "provider_not_configured")
  end

  it "does nothing for a probe another worker already claimed" do
    probe.start!
    allow(AgentProviders::Claude).to receive(:probe)

    described_class.new(probe).call

    expect(AgentProviders::Claude).not_to have_received(:probe)
    expect(probe.reload.status).to eq("running")
  end

  it "does not overwrite a probe that timed out while it ran" do
    allow(AgentProviders::Claude).to receive(:probe) do
      probe.update_columns(expires_at: 1.minute.ago)
      probe.expire_if_overdue!
      Syrus::Host::ProviderProbes.not_configured_outcome
    end

    described_class.new(probe).call

    expect(probe.reload).to have_attributes(result: "timeout", result_code: "deadline_exceeded")
  end

  describe "the probe MCP server" do
    def rpc(stdin, stdout, id, method, params = {})
      stdin.puts(JSON.generate(jsonrpc: "2.0", id: id, method: method, params: params))
      JSON.parse(stdout.gets)
    end

    it "records the arguments of every call, including wrong ones" do
      Dir.mktmpdir do |dir|
        capture = File.join(dir, "calls.jsonl")
        File.write(capture, "")
        Open3.popen3(Rails.root.join("bin/provider-probe-sidecar").to_s, "--capture", capture) do |stdin, stdout, _stderr, _wait|
          stdin.sync = true
          rpc(stdin, stdout, 1, "initialize", protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "spec", version: "1" })
          listed = rpc(stdin, stdout, 2, "tools/list")
          expect(listed.dig("result", "tools").map { |tool| tool["name"] }).to eq([ described_class::TOOL_NAME ])
          rpc(stdin, stdout, 3, "tools/call", name: described_class::TOOL_NAME, arguments: { token: "abc" })
          rpc(stdin, stdout, 4, "tools/call", name: described_class::TOOL_NAME, arguments: { other: 1 })
          stdin.close
        end

        expect(File.readlines(capture).map { |line| JSON.parse(line) }).to eq([ { "token" => "abc" }, { "other" => 1 } ])
      end
    end
  end
end
