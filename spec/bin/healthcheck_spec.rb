require "rails_helper"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

# The healthcheck script runs as a fresh process from K8s liveness, not
# inside the Rails worker. Bundler isn't pre-activated there, so the
# script must activate gems itself before requiring mysql2. These tests
# spawn it as a subprocess so we exercise the same load path K8s does.
#
# Caveat: in a dev environment where mysql2 is installed into the
# system gemset (rbenv's gemdir), `require "mysql2"` will succeed even
# without `require "bundler/setup"` — so this spec can't fully
# reproduce the K3s container's deployment-install gem layout (where
# mysql2 only exists under vendor/bundle). The spec still pins useful
# behavior: the script must reach the env-var check without dying on
# any earlier require, and it must produce the expected exit code +
# diagnostic stderr when env vars are missing. That's enough to catch
# accidental removal of bundler setup AND removal of the env! guard
# both — even if it can't catch the specific K3s LoadError mode.
RSpec.describe "bin/healthcheck", :ci_only do
  let(:script) { Rails.root.join("bin/healthcheck").to_s }

  # Bundler.with_unbundled_env approximates "process started by K8s with
  # no already-activated bundle" — the condition under which the K3s pod
  # was crashing with LoadError: cannot load such file -- mysql2. The
  # process still needs the image/workspace's Bundler install-location
  # config, such as BUNDLE_PATH from the Dockerfile or BUNDLE_APP_CONFIG
  # from Syrus's prepared dependency directory, so it can find the gems
  # that were installed before the healthcheck process starts.
  def spawn_clean(env_overrides = {})
    bundler_install_env = ENV.to_h.select do |key, _|
      %w[
        BUNDLE_APP_CONFIG
        BUNDLE_DEPLOYMENT
        BUNDLE_PATH
        BUNDLE_USER_CACHE
        BUNDLE_USER_HOME
        BUNDLE_WITHOUT
      ].include?(key)
    end

    Bundler.with_unbundled_env do
      env = ENV.to_h.merge(bundler_install_env).merge(env_overrides)
      Open3.capture3(env, RbConfig.ruby, script, unsetenv_others: true)
    end
  end

  it "loads mysql2 via Bundler.setup without LoadError" do
    # No DB env vars supplied → script should reach the env! check and
    # exit 2. The key thing being tested is that it DOESN'T die earlier
    # with LoadError on `require "mysql2"`.
    stdout, stderr, status = spawn_clean(
      "SYRUS_DATABASE_PASSWORD" => nil,
      "HOME" => ENV.fetch("HOME"),
      "PATH" => ENV.fetch("PATH")
    )

    expect(stderr).not_to include("LoadError")
    expect(stderr).not_to include("cannot load such file")
    expect(stderr).to include("missing required env var SYRUS_DATABASE_PASSWORD")
    expect(status.exitstatus).to eq(2), "expected exit 2 from env-check, got #{status.exitstatus}: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
  end

  it "does not fail liveness when the queue DB is temporarily unreachable" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "mysql2.rb"), <<~RUBY)
        module Mysql2
          class Error < StandardError; end
          class Client
            def initialize(*)
              raise Error, "simulated connection outage"
            end
          end
        end
      RUBY

      stdout, stderr, status = spawn_clean(
        "HOME" => ENV.fetch("HOME"),
        "PATH" => ENV.fetch("PATH"),
        "RUBYLIB" => dir,
        "SYRUS_DATABASE_PASSWORD" => "secret"
      )

      expect(status).to be_success, "expected DB outage to keep liveness green, got #{status.exitstatus}: stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stderr).to include("DB error: Mysql2::Error: simulated connection outage")
    end
  end

  # A fake mysql2 that answers the heartbeat query with a fixed count and
  # records the SQL it was asked, so the spec can pin both the exit code and
  # the per-pod scoping without a real MySQL.
  def with_fake_mysql(live:)
    Dir.mktmpdir do |dir|
      sql_log = File.join(dir, "queries.log")
      File.write(File.join(dir, "mysql2.rb"), <<~RUBY)
        module Mysql2
          class Error < StandardError; end
          class Client
            def initialize(*); end
            def escape(value) = value.gsub("'", "''")
            def close; end

            def query(sql)
              File.write(#{sql_log.inspect}, sql, mode: "a")
              [ { "live" => #{live} } ]
            end
          end
        end
      RUBY
      yield dir, -> { File.exist?(sql_log) ? File.read(sql_log) : "" }
    end
  end

  # Fabricates /proc/uptime and /proc/1/stat so the container looks
  # `age_seconds` old: PID 1 started at tick (uptime - age) * 100.
  def fake_proc(dir, age_seconds:)
    proc_root = File.join(dir, "proc")
    FileUtils.mkdir_p(File.join(proc_root, "1"))
    uptime = 10_000.0
    start_ticks = ((uptime - age_seconds) * 100).to_i
    File.write(File.join(proc_root, "uptime"), "#{uptime} 1234.0\n")
    fields = [ "S" ] + Array.new(18, "0") + [ start_ticks.to_s, "0", "0" ]
    File.write(File.join(proc_root, "1", "stat"), "1 (ruby (worker)) #{fields.join(" ")}\n")
    proc_root
  end

  def probe_env(dir, overrides = {})
    {
      "HOME" => ENV.fetch("HOME"),
      "PATH" => ENV.fetch("PATH"),
      "RUBYLIB" => dir,
      "SYRUS_DATABASE_PASSWORD" => "secret",
      "HEALTHCHECK_HOSTNAME" => "syrus-worker-7d9f-abcde",
      "HEALTHCHECK_PROC_ROOT" => File.join(dir, "no-proc")
    }.merge(overrides)
  end

  it "counts only heartbeats registered by this pod's hostname" do
    with_fake_mysql(live: 2) do |dir, queries|
      stdout, stderr, status = spawn_clean(probe_env(dir))

      expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stdout).to include("2 live processes on syrus-worker-7d9f-abcde")
      expect(queries.call).to include("hostname = 'syrus-worker-7d9f-abcde'")
      expect(queries.call).to include("last_heartbeat_at > UTC_TIMESTAMP() - INTERVAL 180 SECOND")
    end
  end

  it "fails when this pod has no fresh heartbeat, even if other pods do" do
    # The fake answers the hostname-scoped query, so a zero here is exactly
    # the state "other workers heartbeat, this one doesn't".
    with_fake_mysql(live: 0) do |dir, _queries|
      proc_root = fake_proc(dir, age_seconds: 3_600)
      stdout, stderr, status = spawn_clean(probe_env(dir, "HEALTHCHECK_PROC_ROOT" => proc_root))

      expect(status.exitstatus).to eq(1), "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stderr).to include("no SolidQueue processes on syrus-worker-7d9f-abcde heartbeating")
    end
  end

  it "fails without a heartbeat when the container age cannot be read" do
    with_fake_mysql(live: 0) do |dir, _queries|
      _stdout, _stderr, status = spawn_clean(probe_env(dir))

      expect(status.exitstatus).to eq(1)
    end
  end

  it "stays live during the startup grace before the supervisor registers" do
    with_fake_mysql(live: 0) do |dir, _queries|
      proc_root = fake_proc(dir, age_seconds: 30)
      stdout, stderr, status = spawn_clean(probe_env(dir, "HEALTHCHECK_PROC_ROOT" => proc_root))

      expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stdout).to include("starting (container up 30s, grace 120s")
    end
  end

  it "escapes the hostname it interpolates into the query" do
    with_fake_mysql(live: 1) do |dir, queries|
      _stdout, _stderr, status = spawn_clean(probe_env(dir, "HEALTHCHECK_HOSTNAME" => "pod'x"))

      expect(status).to be_success
      expect(queries.call).to include("hostname = 'pod''x'")
    end
  end
end
