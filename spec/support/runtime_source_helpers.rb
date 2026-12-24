require "tmpdir"

# Fakes for runtime source delivery specs: a real git working tree on the
# "server" side, a SourceStore over a temp dir as the "worker" filesystem, and
# a relay peer that hands every RPC to the worker-side handler in process.
# No daemon, network or Mac is involved.
module RuntimeSourceHelpers
  Context = Struct.new(:session) do
    def remaining = 30.0
    def cancelled? = false
  end

  # Stands in for RuntimeRelay::WorkerRelay: same `call` signature, JSON round
  # trip like the real wire, and hooks for fault injection.
  class FakeWorkerRelay
    attr_reader :calls
    attr_accessor :before_call, :connected

    def initialize(handler)
      @handler = handler
      @calls = []
      @connected = true
    end

    def call(handler_key, method, params = {}, session: nil, deadline: 30)
      raise RuntimeRelay::Disconnected, "worker is not connected" unless @connected

      @calls << { handler: handler_key, method: method, params: params, session: session, deadline: deadline }
      before_call&.call(method, params)
      raise ArgumentError, "unexpected handler #{handler_key}" unless handler_key == RuntimeRelay::SourceHandler::HANDLER_KEY

      JSON.parse(JSON.generate(@handler.call(method, JSON.parse(JSON.generate(params)), Context.new(session.to_s))))
    end

    def methods_called = @calls.map { |call| call[:method] }
  end

  def git!(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir.to_s, "-c", "user.email=t@example.test", "-c", "user.name=Test", *args)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out
  end

  def make_repo(files = {})
    dir = Dir.mktmpdir("source-tree")
    git!(dir, "init", "-q", "-b", "main")
    files.each { |path, content| write_file(dir, path, content) }
    git!(dir, "add", "-A")
    git!(dir, "commit", "-q", "--allow-empty", "-m", "init")
    dir
  end

  def write_file(dir, path, content)
    full = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end
end

RSpec.configure { |config| config.include RuntimeSourceHelpers, :runtime_source }
