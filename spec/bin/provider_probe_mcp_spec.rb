require "rails_helper"
require "open3"

RSpec.describe "bin/provider-probe-mcp" do
  it "advertises and records the fixed tool call" do
    Dir.mktmpdir do |dir|
      output = File.join(dir, "call.json")
      requests = [
        { jsonrpc: "2.0", id: 1, method: "initialize" },
        { jsonrpc: "2.0", id: 2, method: "tools/list" },
        { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "complete_provider_probe", arguments: { nonce: "n", value: "syrus-provider-probe" } } }
      ].map { |request| JSON.generate(request) }.join("\n") + "\n"

      stdout, stderr, status = Open3.capture3(Rails.root.join("bin/provider-probe-mcp").to_s, output, stdin_data: requests)

      expect(status).to be_success, stderr
      expect(stdout.lines.map { |line| JSON.parse(line) }.size).to eq(3)
      expect(JSON.parse(File.read(output))).to eq("nonce" => "n", "value" => "syrus-provider-probe")
    end
  end
end
