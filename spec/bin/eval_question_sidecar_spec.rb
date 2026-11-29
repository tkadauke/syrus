require "rails_helper"
require "mcp"

RSpec.describe "bin/eval-question-sidecar", :ci_only do
  it "exposes only ask_user_question and captures its structured call" do
    capture = Rails.root.join("tmp/eval-question-#{SecureRandom.hex(4)}.json")
    transport = MCP::Client::Stdio.new(
      command: Rails.root.join("bin/eval-question-sidecar").to_s,
      args: [ "--capture", capture.to_s ],
      read_timeout: 10
    )
    client = MCP::Client.new(transport:)
    client.connect

    expect(client.tools.map(&:name)).to eq([ "ask_user_question" ])
    client.call_tool(
      name: "ask_user_question",
      arguments: {
        questions: [ { question: "Which representation?" } ],
        defaults: [ "Keep decimal strings" ]
      }
    )
    expect(JSON.parse(File.read(capture))).to eq(
      "questions" => [ { "question" => "Which representation?" } ],
      "defaults" => [ "Keep decimal strings" ]
    )
  ensure
    transport&.close
    FileUtils.rm_f(capture) if capture
  end
end
