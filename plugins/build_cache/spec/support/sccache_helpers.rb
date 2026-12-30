require "tmpdir"
require "shellwords"

module SccacheHelpers
  extend ActiveSupport::Concern

  included do
    around do |example|
      original = ENV.to_h.slice("PATH", "SYRUS_DATA_ROOT", "SYRUS_XCODE_COMPILATION_CACHE_ROOT")
      Dir.mktmpdir("build-cache") do |dir|
        @cache_dir = Pathname(dir)
        ENV["PATH"] = "#{dir}:#{original.fetch('PATH')}"
        ENV["SYRUS_DATA_ROOT"] = dir
        ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"] = File.join(dir, "cache", "xcode")
        example.run
      end
    ensure
      %w[PATH SYRUS_DATA_ROOT SYRUS_XCODE_COMPILATION_CACHE_ROOT].each { |key| ENV[key] = original[key] }
    end
  end

  def install_sccache(stdout: "", status: 0)
    binary = @cache_dir.join("sccache")
    binary.write(<<~SH)
      #!/bin/sh
      case "$1" in
        --stop-server) echo "$SCCACHE_SERVER_PORT $SCCACHE_BUCKET" >> #{Shellwords.escape(stop_log.to_s)} ;;
        --show-stats) echo #{Shellwords.escape(stdout)} ;;
        *) exit 1 ;;
      esac
      exit #{status}
    SH
    binary.chmod(0o755)
  end

  def stop_log = @cache_dir.join("stops")

  def simulate_probe_timeout
    install_sccache
    # Let the real probe drain its output, then simulate the backend's timeout
    # outcome without waiting for a wall-clock deadline.
    allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |run, request|
      result = run.call(request)
      next result unless request.command.include?("sccache")

      @probe = request
      result.with(timed_out: true)
    end
  end

  def prepare_workspace(workflow)
    path = WorkflowWorkspace.path_for(workflow)
    path.mkpath
    yield path if block_given?
    system("git", "init", "-q", chdir: path, exception: true)
    system("git", "add", ".", chdir: path, exception: true)
    system("git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
      "commit", "-qm", "Fixture", "--allow-empty", chdir: path, exception: true)
  end
end
