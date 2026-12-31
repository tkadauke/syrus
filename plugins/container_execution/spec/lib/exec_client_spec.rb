require "spec_helper"
require "json"
require "socket"
require "stringio"
require "tmpdir"
require_relative "../../lib/container_execution/exec_client"

# Drives the client against a fake broker on a real Unix socket, speaking the
# same chunked frame stream the Go broker sends.
RSpec.describe ContainerExecution::ExecClient do
  around do |example|
    # Unix socket paths are short; the default macOS tmpdir is not.
    Dir.mktmpdir("exec", "/tmp") do |dir|
      @socket_path = File.join(dir, "b.sock")
      @server = UNIXServer.new(@socket_path)
      example.run
    ensure
      @server&.close
    end
  end

  let(:token) { "t" * 32 }
  let(:env) { { "SYRUS_CONTAINER_EXECUTION_BROKER" => "unix:#{@socket_path}", "SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN" => token } }
  let(:spec_json) { JSON.generate("name" => "syrus-exec-a", "image" => "i", "command" => [ "true" ]) }

  def frame(kind, payload) = [ kind, payload.bytesize ].pack("CN") + payload

  # Serves one connection: records the request, then answers with status and
  # the given body chunks (each sent as one HTTP chunk; nil ends the body
  # without the terminating chunk, as a dropped connection would).
  def serve(status:, chunks:, requests: [])
    Thread.new do
      client = @server.accept
      head = +""
      head << client.gets until head.end_with?("\r\n\r\n")
      length = head[/Content-Length: (\d+)/, 1].to_i
      requests << { head: head, body: client.read(length) }
      client.write("HTTP/1.1 #{status} X\r\nTransfer-Encoding: chunked\r\n\r\n")
      chunks.each do |chunk|
        break client.close if chunk.nil?

        client.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n")
      end
      client.write("0\r\n\r\n") unless client.closed?
      client.close unless client.closed?
    end
  end

  def main(argv = [], stdin: StringIO.new(spec_json))
    stdout = StringIO.new
    stderr = StringIO.new
    code = described_class.main(argv, stdin: stdin, stdout: stdout, stderr: stderr, env: env)
    [ code, stdout.string, stderr.string ]
  end

  it "streams the container's output and exits with its status" do
    requests = []
    # A frame split across chunks must still be read whole.
    body = frame(1, "hello\n") + frame(2, "warn\n") + frame(3, '{"exit_code":7}')
    server = serve(status: 200, chunks: [ body[0, 3], body[3..] ], requests: requests)

    code, stdout, stderr = main
    server.join

    expect([ code, stdout, stderr ]).to eq([ 7, "hello\n", "warn\n" ])
    expect(requests.first[:head]).to start_with("POST /v1/runs HTTP/1.1").and include("Authorization: Bearer #{token}")
    expect(requests.first[:body]).to eq(spec_json)
  end

  it "fails like Docker's client when the broker refuses the run" do
    server = serve(status: 403, chunks: [ '{"error":"user \"0\" must be a non-root numeric uid[:gid]"}' ])

    code, _stdout, stderr = main
    server.join

    expect(code).to eq(125)
    expect(stderr).to include("broker refused the run (403)", "non-root")
  end

  it "fails when the broker reports an error frame" do
    server = serve(status: 200, chunks: [ frame(4, '{"error":"image i: denied"}') ])

    code, _stdout, stderr = main
    server.join

    expect([ code, stderr ]).to eq([ 125, "syrus-exec: image i: denied\n" ])
  end

  it "fails when the connection drops before the exit frame" do
    server = serve(status: 200, chunks: [ frame(1, "partial"), nil ])

    code, stdout, stderr = main
    server.join

    expect([ code, stdout ]).to eq([ 125, "partial" ])
    expect(stderr).to include("closed before the run finished")
  end

  it "fails when no broker listens" do
    @server.close
    File.delete(@socket_path)

    code, _stdout, stderr = main

    expect(code).to eq(125)
    expect(stderr).to include("cannot reach the broker")
  end

  it "takes the spec, address and token file from arguments" do
    token_file = File.join(File.dirname(@socket_path), "token")
    File.write(token_file, "#{token}\n")
    requests = []
    server = serve(status: 200, chunks: [ frame(3, '{"exit_code":0}') ], requests: requests)

    code = described_class.main([ "--broker", "unix:#{@socket_path}", "--token-file", token_file, "--spec-json", spec_json ],
      stdin: StringIO.new, stdout: StringIO.new, stderr: StringIO.new, env: {})
    server.join

    expect(code).to eq(0)
    expect(requests.first[:head]).to include("Authorization: Bearer #{token}")
  end

  it "forwards a signal to the run by name" do
    requests = []
    server = serve(status: 204, chunks: [], requests: requests)
    forwarder = described_class::SignalForwarder.new(
      described_class::Connection.new("unix:#{@socket_path}", token), "syrus-exec-a", StringIO.new
    )
    forwarder.install
    Process.kill("USR2", Process.pid)
    expect(server.join(60)).to be(server), "broker never received the forwarded signal"

    expect(requests.first[:head]).to start_with("POST /v1/runs/syrus-exec-a/signal?signal=USR2 HTTP/1.1")
  ensure
    forwarder&.uninstall
  end
end
