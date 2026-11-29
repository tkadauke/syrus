require "rails_helper"
require "mcp"

RSpec.describe "bin/eval-question-sidecar", :ci_only do
  it "exposes only ask_user_question and captures its structured call" do
    capture = Tempfile.new("eval-question")
    client, transport = connect_sidecar(capture.path, capture.stat)

    expect(client.tools.map(&:name)).to eq([ "ask_user_question" ])
    client.call_tool(
      name: "ask_user_question",
      arguments: {
        questions: [ { question: "Which representation?" } ],
        defaults: [ "Keep decimal strings" ]
      }
    )
    capture.rewind
    expect(JSON.parse(capture.read)).to eq(
      "questions" => [ { "question" => "Which representation?" } ],
      "defaults" => [ "Keep decimal strings" ]
    )
  ensure
    transport&.close
    capture&.close!
  end

  it "rejects a capture path replaced with a symlink without modifying its target" do
    capture = Tempfile.new("eval-question")
    capture_path = capture.path
    original_stat = capture.stat
    target = Tempfile.new("eval-question-target")
    target.write("unchanged")
    target.flush
    capture.unlink
    File.symlink(target.path, capture_path)
    client, transport = connect_sidecar(capture_path, original_stat)

    expect {
      client.call_tool(
        name: "ask_user_question",
        arguments: { questions: [ { question: "Which representation?" } ], defaults: [ "Decimal" ] }
      )
    }.to raise_error(MCP::Client::ServerError)
    target.rewind
    expect(target.read).to eq("unchanged")
  ensure
    transport&.close
    FileUtils.rm_f(capture_path) if capture_path
    capture&.close!
    target&.close!
  end

  def connect_sidecar(path, stat)
    transport = MCP::Client::Stdio.new(
      command: Rails.root.join("bin/eval-question-sidecar").to_s,
      args: [
        "--capture", path.to_s,
        "--capture-device", stat.dev.to_s,
        "--capture-inode", stat.ino.to_s
      ],
      read_timeout: 10
    )
    client = MCP::Client.new(transport:)
    client.connect
    [ client, transport ]
  end
end
