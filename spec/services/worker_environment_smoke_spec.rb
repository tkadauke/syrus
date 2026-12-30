require "rails_helper"

RSpec.describe WorkerEnvironmentSmoke do
  # A check double: answers a fixed result without touching the host.
  def fake_check(name, result)
    Class.new do
      define_method(:name) { name }
      define_method(:call) { |shell:, env:| result.respond_to?(:call) ? result.call(env) : result }
    end.new
  end

  def passed(essential: false) = { "status" => "passed", "detail" => "ok", "essential" => essential }
  def failed(reason, essential: false) = { "status" => "failed", "reason" => reason, "essential" => essential }

  after { described_class.reset! }

  describe "#call" do
    it "passes when every check passes" do
      report = described_class.new(checks: [ fake_check("git", passed(essential: true)), fake_check("npm", passed) ]).call

      expect(report).to include("version" => 1, "status" => "passed", "failed" => [])
      expect(report.fetch("checks").keys).to contain_exactly("git", "npm")
      expect(report.fetch("checks").fetch("git")).to include("status" => "passed", "duration_ms" => be_a(Integer))
    end

    it "is degraded, not failed, when only non-essential checks fail" do
      report = described_class.new(checks: [
        fake_check("git", passed(essential: true)),
        fake_check("mysql_client", failed("no mysql_config found"))
      ]).call

      expect(report).to include("status" => "degraded", "failed" => [ "mysql_client" ])
    end

    it "fails when an essential check fails" do
      report = described_class.new(checks: [
        fake_check("workflow_data_root", failed("flock failed", essential: true)),
        fake_check("mysql_client", failed("no mysql_config found"))
      ]).call

      expect(report).to include("status" => "failed", "failed" => %w[mysql_client workflow_data_root])
    end

    it "records a check that raises as failed instead of taking the report down" do
      exploding = fake_check("node", ->(_env) { raise Errno::EIO, "disk on fire" })

      report = described_class.new(checks: [ exploding ]).call

      expect(report.fetch("failed")).to eq([ "node" ])
      expect(report.dig("checks", "node", "reason")).to include("Errno::EIO")
    end

    # Checks must see exactly what a prepare command sees, so a variable the
    # worker has but prepare does not forward cannot make a check pass.
    it "hands checks only the forwarded prepare environment" do
      seen = nil
      check = fake_check("probe", ->(env) { seen = env; passed })

      described_class.new(checks: [ check ], env: { "PATH" => "/opt/tools/bin", "HOME" => "/home/syrus", "RAILS_ENV" => "production" }).call

      expect(seen).to include("PATH" => "/opt/tools/bin", "HOME" => "/home/syrus")
      expect(seen).not_to have_key("RAILS_ENV")
    end
  end

  describe ".failed_checks / .blocking_failures" do
    let(:report) { { "failed" => %w[mysql_client gh], "checks" => { "mysql_client" => { "reason" => "no mysql_config" } } } }

    it "intersects a report's failures with what a step needs" do
      expect(described_class.blocking_failures(report, %w[git mysql_client])).to eq([ "mysql_client" ])
      expect(described_class.blocking_failures(report, %w[git node])).to eq([])
    end

    it "treats a missing or malformed report as unknown, never as broken" do
      expect(described_class.failed_checks(nil)).to eq([])
      expect(described_class.failed_checks("garbage")).to eq([])
      expect(described_class.blocking_failures(nil, %w[git mysql_client])).to eq([])
    end

    it "names the reason for each failure" do
      expect(described_class.failure_reasons(report, [ "mysql_client" ])).to eq("mysql_client" => "no mysql_config")
    end
  end

  describe ".publishable?" do
    it "publishes only from worker processes outside the test suite" do
      allow(Rails.env).to receive(:test?).and_return(false)

      expect(described_class.publishable?(env: { "SYRUS_ROLE" => "worker" })).to be(true)
      expect(described_class.publishable?(env: { "SYRUS_ROLE" => "web" })).to be(false)
      expect(described_class.publishable?(env: { "SYRUS_ROLE" => "worker", "SYRUS_WORKER_ENVIRONMENT_SMOKE" => "0" })).to be(false)
    end

    it "never publishes from the test suite" do
      expect(described_class.publishable?(env: { "SYRUS_ROLE" => "worker" })).to be(false)
    end
  end

  describe ".refresh_if_stale!" do
    it "computes once and reuses the report until the refresh interval passes" do
      allow(described_class).to receive(:new).and_wrap_original do |build|
        build.call(checks: [ fake_check("git", passed) ])
      end

      first = described_class.refresh_if_stale!
      again = described_class.refresh_if_stale!
      later = described_class.refresh_if_stale!(now: Time.now + described_class::REFRESH_INTERVAL_SECONDS + 1)

      expect(first).to equal(again)
      expect(later).not_to equal(first)
      expect(later.dig("checks", "git", "status")).to eq("passed")
      expect(described_class.current).to equal(later)
    end
  end

  # Regression: a host-wide stall timed out every Linux worker's compile
  # checks in the same round. Each worker then reported c_compiler and
  # mysql_client failed, the whole pool was ineligible for landing work until
  # the next refresh, and the merge trains dispatched in that window failed at
  # once with no_capable_worker.
  describe ".refresh! after a check times out" do
    def report_with(checks)
      failed, status = described_class.summarize(checks)
      { "observed_at" => Time.now.utc.iso8601, "status" => status, "failed" => failed, "checks" => checks }
    end

    let(:timed_out) { failed("native extension build failed: timed out").merge("timed_out" => true) }

    def refresh_with(*reports)
      queue = reports.dup
      allow(described_class).to receive(:compute) { queue.shift }
      reports.map { described_class.refresh! }
    end

    it "keeps the previous pass for one round, then fails a check that keeps timing out" do
      healthy = report_with("git" => passed(essential: true), "c_compiler" => passed)
      stalled = report_with("git" => passed(essential: true), "c_compiler" => timed_out)

      _, once, twice = refresh_with(healthy, stalled, stalled)

      expect(once).to include("status" => "passed", "failed" => [])
      expect(once.dig("checks", "c_compiler")).to include("status" => "passed", "carried_forward" => true,
        "timed_out_reason" => "native extension build failed: timed out")
      expect(described_class.blocking_failures(once, %w[c_compiler])).to be_empty

      expect(twice).to include("status" => "degraded", "failed" => [ "c_compiler" ])
      expect(described_class.blocking_failures(twice, %w[c_compiler])).to eq([ "c_compiler" ])
    end

    it "still fails a timeout with no earlier pass, and any failure that is not a timeout" do
      broken = failed("a trivial C program does not compile")
      first, = refresh_with(report_with("c_compiler" => timed_out))
      expect(first.fetch("failed")).to eq([ "c_compiler" ])

      described_class.reset!
      _, after = refresh_with(report_with("c_compiler" => passed), report_with("c_compiler" => broken))
      expect(after.fetch("failed")).to eq([ "c_compiler" ])
    end
  end

  describe "running checks" do
    it "runs at most CONCURRENCY checks at a time, so a refresh needs few database connections" do
      running = 0
      peak = 0
      lock = Mutex.new
      barrier = ConcurrentWriterHelper::Barrier.new(callers: described_class::CONCURRENCY, timeout: 60)
      checks = Array.new(described_class::CONCURRENCY * 2 + 1) do |index|
        fake_check("check_#{index}", lambda do |_env|
          lock.synchronize { peak = [ peak, running += 1 ].max }
          barrier.wait(:checks_running)
          lock.synchronize { running -= 1 }
          passed
        end)
      end

      report = described_class.new(checks: checks).call

      expect(report.fetch("checks").keys).to match_array(checks.map(&:name))
      expect(report.fetch("failed")).to be_empty
      expect(peak).to eq(described_class::CONCURRENCY)
    end
  end

  # A worker publishes its report from Solid Queue's fork supervisor, which
  # reaps every exited child with waitpid2(-1). Regression: a check's
  # subprocess could be reaped out from under it there (rarely, under load),
  # and the data-root check crashed with NoMethodError on nil#exitstatus,
  # keeping the host from all work. The checks now run in a forked child,
  # which inherits no reaper thread; ProcessRunner's own guard is specced in
  # process_runner_spec.
  describe ".compute_in_child" do
    def report_process
      allow(described_class).to receive(:new).and_wrap_original do |build|
        check = fake_check("pid", passed.merge("pid" => ::Process.pid))
        build.call(checks: [ check ])
      end
    end

    it "returns the report computed in a separate process" do
      report_process
      report = described_class.compute_in_child

      expect(report).to include("status" => "passed", "failed" => [])
      expect(report.fetch("checks").fetch("pid").fetch("pid")).not_to eq(::Process.pid)
    end

    it "raises ComputeFailed with the child's error, so the caller keeps its report" do
      allow(described_class).to receive(:new).and_raise(IOError, "checks exploded")

      expect { described_class.compute_in_child }
        .to raise_error(described_class::ComputeFailed, /IOError.*checks exploded/)
    end

    it "kills a child that does not finish in time" do
      reader, writer = IO.pipe
      allow(described_class).to receive(:new) { reader.read }
      waiter = nil
      allow(Process).to receive(:detach).and_wrap_original do |detach, pid|
        waiter = detach.call(pid)
      end

      expect { described_class.compute_in_child(timeout: 0) }.to raise_error(described_class::ComputeFailed)
      expect(waiter.join(60)).not_to be_nil, "environment check child was never reaped"
      expect(waiter.value.termsig).to eq(Signal.list.fetch("KILL"))
    ensure
      writer&.close
      reader&.close
      Process.kill(:KILL, waiter.pid) if waiter&.alive?
    end

    it "is how a publishing worker computes its report, and the suite computes in process" do
      report_process
      allow(described_class).to receive(:publishable?).and_return(true)
      expect(described_class.refresh!.fetch("checks").fetch("pid").fetch("pid")).not_to eq(::Process.pid)

      allow(described_class).to receive(:publishable?).and_call_original
      expect(described_class.refresh!.fetch("checks").fetch("pid").fetch("pid")).to eq(::Process.pid)
    end
  end

  describe "WorkerCapabilities publication" do
    before do
      allow(WorkerCapabilities).to receive(:detected_defaults).and_return(capabilities: { "os" => [ "linux" ] }, diagnostics: {})
    end

    it "adds the report to the capability diagnostics of a worker process" do
      allow(described_class).to receive(:publishable?).and_return(true)
      allow(described_class).to receive(:current).and_return("status" => "degraded", "failed" => [ "mysql_client" ])

      diagnostics = WorkerCapabilities.current.fetch(:diagnostics)

      expect(diagnostics.fetch("environment_smoke")).to include("failed" => [ "mysql_client" ])
    end

    it "publishes nothing from a process that is not a worker" do
      expect(WorkerCapabilities.current.fetch(:diagnostics)).not_to have_key("environment_smoke")
    end
  end
end
