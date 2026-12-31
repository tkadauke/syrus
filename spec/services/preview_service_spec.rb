require "rails_helper"

RSpec.describe PreviewService do
  let_it_be(:job) { Factories.job }
  let(:workspace_path) { Dir.mktmpdir }

  after { FileUtils.rm_rf(workspace_path) }

  def create_env(**attrs)
    PreviewEnvironment.create!({
      job: job,
      workspace_path: workspace_path,
      state: "starting"
    }.merge(attrs))
  end

  def poll_once(service, &check)
    run_polls(service, check)
  end

  # Check each completed poll before TERM can trigger shutdown cleanup.
  def run_polls(service, *checks)
    stop = nil
    allow(Signal).to receive(:trap).and_call_original
    allow(Signal).to receive(:trap).with("TERM") { |&handler| stop = handler }
    allow(Signal).to receive(:trap).with("INT")
    allow(service).to receive(:sleep).with(described_class::POLL_INTERVAL_SECONDS) do
      checks.shift&.call
      stop.call if checks.empty?
    end
    service.run
  end

  def configure_preview(path: workspace_path, project_id: nil, **options)
    config = { "preview" => { "start" => "bin/server" }.merge(options.stringify_keys) }
    config["project"] = { "id" => project_id, "label" => "Web" } if project_id
    File.write(File.join(path, ".syrus.yml"), config.to_yaml)
  end

  # A failed final seed keeps the service from starting a long-lived app.
  # Inspect the execution backend's public requests before cleanup.
  def preview_requests
    requests = []
    allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |run, request|
      next run.call(request) unless request.kind == "preview"

      requests << request
      process_result(exit_status: request.display_command == "bin/seed" ? 1 : 0)
    end
    poll_once(described_class.new)
    requests
  end

  def process_result(exit_status: 0, timed_out: false, stopped: false, operator_killed: false)
    ProcessRunner::Result.new(
      exit_status: exit_status,
      timed_out: timed_out,
      stopped: stopped,
      silent_timed_out: false,
      operator_killed: operator_killed,
      aliveness_failed: false,
      duration_s: 0.1,
      spawned_process_id: nil
    )
  end

  def tracked_process(env, **attrs)
    SpawnedProcess.create!(kind: "preview", command: "bin/server", hostname: "preview-host",
      started_at: 1.minute.ago, pid: 99_999, resource_attribution: { "preview_environment_id" => env.id }, **attrs)
  end

  describe "port allocation" do
    before do
      configure_preview(seed: "bin/seed")
      allow(TcpPortAvailability).to receive(:available?).and_return(true)
    end

    it "allocates a port in the configured range" do
      env = create_env
      preview_requests
      expect(env.reload.port).to be_between(PreviewService::PORT_MIN, PreviewService::PORT_MAX)
    end

    it "skips ports already tracked by child processes" do
      occupied = described_class::PORT_MIN
      stub_const("PreviewService::PORT_MAX", occupied)
      running = create_env(state: "running", port: occupied, workspace_path: nil)
      tracked_process(running, finished_at: Time.current, outcome: "succeeded")
      env = create_env(job: Factories.job)
      # The service has restored its handle when it resolves the next preview.
      allow(PreviewCommandSource).to receive(:new).and_wrap_original do |build, *args, **kwargs|
        running.update_column(:port, nil)
        build.call(*args, **kwargs)
      end

      preview_requests
      expect(env.reload).to have_attributes(state: "failed", failed_phase: "boot", port: nil)
    end

    it "skips ports used by active database environments" do
      occupied = described_class::PORT_MIN
      stub_const("PreviewService::PORT_MAX", occupied + 1)
      create_env(state: "running", port: occupied)
      env = create_env(job: Factories.job)

      preview_requests
      expect(env.reload.port).to eq(occupied + 1)
    end

    it "returns no port when the entire range is occupied" do
      allow(TcpPortAvailability).to receive(:available?).and_return(false)
      stub_const("PreviewService::PORT_MAX", described_class::PORT_MIN)
      env = create_env

      preview_requests
      expect(env.reload).to have_attributes(state: "failed", failed_phase: "boot", port: nil)
    end
  end

  def fixed_port(port)
    stub_const("PreviewService::PORT_MIN", port)
    stub_const("PreviewService::PORT_MAX", port)
    allow(TcpPortAvailability).to receive(:available?).with(port).and_return(true)
  end

  describe "child process spawning" do
    before do
      fixed_port(28_000)
      stub_const("PreviewService::INTERNAL_HOST", "127.0.0.1")
      stub_request(:get, "http://127.0.0.1:28000/up").to_return(status: 200)
    end

    it "spawns a process and records a SpawnedProcess audit row" do
      env = create_env
      configure_preview(start: "sleep 60", health_check: "/up")

      poll_once(described_class.new) { expect(env.reload).to be_running }

      process = SpawnedProcess.where(job: job, kind: "preview").sole
      expect(process).to have_attributes(pid: be_a(Integer), command: "sleep 60", workdir: workspace_path)
      expect(process.resource_attribution).to include(
        "preview_environment_id" => env.id, "job_id" => job.id, "port" => 28_000
      )
    end

    it "builds the child process env from the preview config" do
      create_env
      configure_preview(seed: "bin/seed", env: { "RAILS_ENV" => "development" }, unset_env: [ "DATABASE_URL" ])

      expect(preview_requests.sole.env).to include(
        "DATABASE_URL" => nil,
        "RAILS_ENV" => "development",
        "BUNDLE_PATH" => File.join(workspace_path, ".syrus/deps/bundle"),
        "BUNDLE_APP_CONFIG" => File.join(workspace_path, ".syrus/deps/bundle-config")
      )
    end

    it "passes preview env to the spawned app" do
      env = create_env
      configure_preview(start: "sleep 60", health_check: "/up", env: { "RAILS_ENV" => "development" }, unset_env: [ "DATABASE_URL" ])
      app = nil
      allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |run, request|
        app = request if request.kind == "preview"
        run.call(request)
      end

      poll_once(described_class.new)

      expect(app).to have_attributes(env: hash_including("DATABASE_URL" => nil, "RAILS_ENV" => "development", "PORT" => "28000"),
        command: [ "bash", "-c", "sleep 60" ], kind: "preview")
      expect(SpawnedProcess.where(job: job, kind: "preview").sole.resource_attribution)
        .to include("preview_environment_id" => env.id, "port" => 28_000)
    end
  end

  describe "health check" do
    let(:env) { create_env }
    let(:local) { "http://127.0.0.1:28009/up" }

    def check_running(service = described_class.new)
      poll_once(service) do
        expect(env.reload).to be_running
        SpawnedProcess.where(kind: "preview").sole.update!(finished_at: Time.current, outcome: "succeeded")
      end
    end

    before do
      fixed_port(28_009)
      stub_const("PreviewService::INTERNAL_HOST", "127.0.0.1")
      configure_preview(health_check: "/up")
      # Return a durable handle at launch, after the startup scan for existing children.
      env
      allow_any_instance_of(ProcessRunner).to receive(:start) do
        ProcessRunner::BackgroundHandle.find(tracked_process(env).id)
      end
    end

    it "marks the preview running when the server responds with a 200" do
      stub_request(:get, local).to_return(status: 200)
      check_running
    end

    it "retries when the connection is refused" do
      stub_request(:get, local).to_raise(Errno::ECONNREFUSED).then.to_return(status: 200)
      service = described_class.new
      stub_const("PreviewService::HEALTH_CHECK_RETRY_INTERVAL_SECONDS", 7)
      allow(service).to receive(:sleep).with(7) { expect(env.reload).to be_seeding }

      check_running(service)
      expect(WebMock).to have_requested(:get, local).twice
    end

    it "reports a 403 from the proxy target as a host authorization failure" do
      stub_const("PreviewService::INTERNAL_HOST", "preview")
      stub_request(:get, local).to_return(status: 200)
      stub_request(:get, "http://preview:28009/up").to_return(status: 403)

      poll_once(described_class.new)

      expect(env.reload).to have_attributes(state: "failed", failed_phase: "health_check", error_reason: nil)
      expect(env.error_message).to include("403", "config.hosts", "preview")
    end

    it "keeps the bind guidance when the proxy target refuses the connection" do
      stub_const("PreviewService::INTERNAL_HOST", "preview")
      stub_request(:get, local).to_return(status: 200)
      stub_request(:get, "http://preview:28009/up").to_raise(Errno::ECONNREFUSED)

      poll_once(described_class.new)

      expect(env.reload).to have_attributes(state: "failed", failed_phase: "health_check", error_reason: "not_reachable")
      expect(env.error_message).to include("preview:28009", "0.0.0.0")
    end

    it "does not require a second health check when the proxy target is loopback" do
      stub_request(:get, local).to_return(status: 200)
      check_running
      expect(WebMock).to have_requested(:get, local).once
    end
  end

  describe "workspace selection" do
    def requested_revision(env)
      revision = nil
      allow(PreviewWorkspace).to receive(:prepare!).and_call_original
      allow(PreviewWorkspace).to receive(:prepare!).with(env, any_args) do |_record, **options|
        revision = options.fetch(:revision)
        raise "stop after checkout request"
      end
      poll_once(described_class.new)
      revision
    end

    it "checks out head for a job that has not landed" do
      expect(requested_revision(create_env(workspace_path: nil))).to eq(:head)
    end

    it "checks out the merged commit for a landed job" do
      landed_job = Factories.job_record(state: "closed", landed_sha: "abc123")
      expect(requested_revision(create_env(job: landed_job, workspace_path: nil))).to eq(:commit_sha)
    end

    it "checks out head for a closed job with no merged commit sha" do
      closed_job = Factories.job_record(state: "closed", landed_sha: nil)
      expect(requested_revision(create_env(job: closed_job, workspace_path: nil))).to eq(:head)
    end

    it "checks out head for a repository-scoped preview" do
      expect(requested_revision(create_env(job: nil, repository: job.repository, workspace_path: nil))).to eq(:head)
    end
  end

  describe "#poll_starting_environments" do
    it "does not process environments that already have a child entry" do
      env = create_env
      service = described_class.new
      process = tracked_process(env)

      poll_once(service) do
        expect(env.reload).to be_starting
        expect(env.workspace_path).to eq(workspace_path)
        process.update!(finished_at: Time.current, outcome: "succeeded")
      end
    end

    it "marks the environment failed when the preview workspace cannot be prepared" do
      env = create_env(workspace_path: "/nonexistent/path")
      service = described_class.new
      allow(PreviewWorkspace).to receive(:prepare!).and_call_original
      allow(PreviewWorkspace).to receive(:prepare!).with(env, revision: :head).and_raise("checkout failed")

      poll_once(service)
      expect(env.reload.state).to eq("failed")
      expect(env.error_message).to eq("checkout failed")
      expect(env.error_reason).to be_nil
      expect(env.failed_phase).to eq("prepare")
    end

    it "tags the failure with error_reason not_reachable when the proxy target can't reach the app" do
      env = create_env(workspace_path: "/nonexistent/path")
      service = described_class.new
      allow(PreviewWorkspace).to receive(:prepare!).and_call_original
      allow(PreviewWorkspace).to receive(:prepare!).with(env, revision: :head)
        .and_raise(PreviewService::NotReachableError, "preview process is healthy on 127.0.0.1:28009 but is not reachable at preview:28009; configure the preview start command to bind to 0.0.0.0")

      poll_once(service)
      expect(env.reload.state).to eq("failed")
      expect(env.error_reason).to eq("not_reachable")
      expect(env.failed_phase).to eq("health_check")
      expect(env.error_message).to include("configure the preview start command to bind to 0.0.0.0")
    end

    it "records the phase of a failing seed command, not whatever its message says" do
      env = create_env
      configure_preview(seed: "echo boot failed >&2; exit 1")

      poll_once(described_class.new)

      expect(env.reload).to have_attributes(state: "failed", failed_phase: "seed")
    end

    it "records the phase and leaves it unset for a failure that did not name one" do
      env = create_env(workspace_path: "/nonexistent/path")
      allow(PreviewWorkspace).to receive(:prepare!).and_raise(PreviewService::PhaseError.new("seed database", "boot"))
      poll_once(described_class.new)
      expect(env.reload).to have_attributes(state: "failed", failed_phase: "boot")

      other = create_env
      allow_any_instance_of(PreviewCommandSource).to receive(:resolve).and_raise("seed database")
      poll_once(described_class.new)
      expect(other.reload).to have_attributes(state: "failed", failed_phase: nil)
    end

    it "does not offer bind remediation when the proxy target returns an HTTP error" do
      env = create_env(workspace_path: "/nonexistent/path")
      service = described_class.new
      allow(PreviewWorkspace).to receive(:prepare!).and_call_original
      allow(PreviewWorkspace).to receive(:prepare!).with(env, revision: :head)
        .and_raise(PreviewService::HttpStatusError, "preview process returned HTTP 403 Forbidden")

      poll_once(service)

      expect(env.reload.error_reason).to be_nil
      expect(env.error_message).to include("HTTP 403 Forbidden")
    end

    it "stores the configured internal host for the web proxy target" do
      stub_const("PreviewService::INTERNAL_HOST", "preview")
      env = create_env
      configure_preview(seed: "bin/seed")
      stub_const("PreviewService::PORT_MIN", 28_008)
      stub_const("PreviewService::PORT_MAX", 28_008)
      allow(TcpPortAvailability).to receive(:available?).and_call_original
      allow(TcpPortAvailability).to receive(:available?).with(28_008).and_return(true)

      preview_requests

      expect(env.reload.internal_host).to eq("preview")
      expect(env.port).to eq(28_008)
    end

    it "prepares a repository-scoped workspace (no job) with the :head revision" do
      env = PreviewEnvironment.create!(repository: job.repository, state: "starting")
      configure_preview(seed: "bin/seed")
      allow(PreviewWorkspace).to receive(:prepare!).and_call_original
      allow(PreviewWorkspace).to receive(:prepare!).with(env, revision: :head).and_return(workspace_path)

      expect(preview_requests.sole.chdir.to_s).to eq(workspace_path)
      expect(env.reload.failed_phase).to eq("seed")
    end

    it "marks the environment failed when seed exits non-zero and does not spawn the app" do
      env = create_env
      configure_preview(seed: "bin/seed")

      requests = preview_requests

      expect(requests.map(&:display_command)).to eq([ "bin/seed" ])
      expect(requests.first).to have_attributes(
        mounts: ProcessRunner.mounts(workspace_path, read_write: workspace_path),
        timeout: described_class::PREVIEW_COMMAND_TIMEOUT_SECONDS, kind: "preview", job: env.job
      )
      expect(env.reload).to have_attributes(state: "failed", failed_phase: "seed")
    end
  end

  describe "seed commands" do
    it "runs configured setup commands before seed/start" do
      env = create_env
      configure_preview(setup: [ "bundle install", "npm ci" ], seed: "bin/seed", env: { "RAILS_ENV" => "development" })

      requests = preview_requests

      expect(requests.map(&:display_command)).to eq([ "bundle install", "npm ci", "bin/seed" ])
      requests.each do |request|
        expect(request).to have_attributes(
          env: hash_including("RAILS_ENV" => "development"),
          command: [ "bash", "-c", request.display_command ],
          mounts: ProcessRunner.mounts(workspace_path, read_write: workspace_path),
          network: "prepare", timeout: described_class::PREVIEW_COMMAND_TIMEOUT_SECONDS, kind: "preview", job: env.job
        )
      end
    end

    it "passes preview env to the seed command" do
      env = create_env
      configure_preview(seed: "bin/seed", env: { "RAILS_ENV" => "development" }, unset_env: [ "DATABASE_URL" ])

      expect(preview_requests.sole).to have_attributes(
        env: hash_including("DATABASE_URL" => nil, "RAILS_ENV" => "development"),
        command: [ "bash", "-c", "bin/seed" ],
        mounts: ProcessRunner.mounts(workspace_path, read_write: workspace_path),
        network: "prepare", timeout: described_class::PREVIEW_COMMAND_TIMEOUT_SECONDS, kind: "preview",
        job: env.job, display_command: "bin/seed"
      )
    end

    it "runs nested project commands from the project directory with the checkout root writable" do
      project_path = File.join(workspace_path, "apps/web")
      FileUtils.mkdir_p(project_path)
      configure_preview(path: project_path, project_id: "web", seed: "bin/seed")
      create_env(project_id: "web")

      expect(preview_requests.sole).to have_attributes(
        command: [ "bash", "-c", "bin/seed" ],
        mounts: ProcessRunner.mounts(project_path, read_write: workspace_path)
      )
    end

    it "fails the preview when a seed command exits non-zero" do
      env = create_env
      configure_preview(seed: "exit 1")

      poll_once(described_class.new)

      expect(env.reload).to have_attributes(state: "failed", failed_phase: "seed")
      expect(SpawnedProcess.where(job: job, kind: "preview").sole.exit_status).to eq(1)
    end

    it "times out a hanging seed command and moves the environment out of seeding" do
      stub_const("PreviewService::PREVIEW_COMMAND_TIMEOUT_SECONDS", 1)
      env = create_env
      service = described_class.new
      configure_preview(seed: "exec sleep 120")

      poll_once(service)

      expect(env.reload.state).to eq("failed")
      expect(env.failed_phase).to eq("seed")
      expect(SpawnedProcess.where(job: job, kind: "preview").pluck(:command)).not_to include("bin/server")
      expect(SpawnedProcess.where(kind: "preview", job: env.job).last.outcome).to eq("timed_out")
    end
  end

  describe "TTL expiration" do
    it "stops environments past their expires_at" do
      env = create_env(state: "running", expires_at: 2.minutes.ago, port: 28002)
      service = described_class.new

      travel((described_class::TTL_CHECK_INTERVAL_SECONDS + 1).seconds) { poll_once(service) }

      expect(env.reload.state).to eq("stopped")
      expect(env.workspace_path).to be_nil
    end

    it "does not stop environments with future expires_at" do
      service = described_class.new
      env = create_env(state: "running", expires_at: 1.day.from_now, port: 28003)

      travel((described_class::TTL_CHECK_INTERVAL_SECONDS + 1).seconds) { poll_once(service) }

      expect(env.reload.state).to eq("running")
    end

    it "does not stop environments with no expires_at" do
      env = create_env(state: "running", expires_at: nil, port: 28004)
      service = described_class.new

      travel((described_class::TTL_CHECK_INTERVAL_SECONDS + 1).seconds) { poll_once(service) }

      expect(env.reload.state).to eq("running")
    end
  end

  describe "external stop requests" do
    it "cancels tracked children through their managed handles" do
      service = described_class.new
      env = create_env(state: "stopping", port: 28_011)
      process = tracked_process(env)

      poll_once(service) do
        expect(process.reload).to be_kill_requested
        expect(env.reload).to be_stopping
        process.update!(finished_at: Time.current, outcome: "operator_killed")
      end
    end

    it "marks already-stopping environments without a tracked child as stopped" do
      service = described_class.new
      env = create_env(state: "stopping", port: 28_011)

      poll_once(service)

      expect(env.reload.state).to eq("stopped")
      expect(env.workspace_path).to be_nil
    end

    it "does not spawn the app when stop is requested during setup" do
      env = create_env
      service = described_class.new
      configure_preview(setup: [ "bin/setup-preview" ])
      commands = []
      allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |run, request|
        next run.call(request) unless request.kind == "preview"

        commands << request.display_command
        process_result(stopped: true, exit_status: nil)
      end

      poll_once(service)

      expect(commands).to eq([ "bin/setup-preview" ])
      expect(env.reload.state).to eq("stopped")
    end
  end

  describe "spawned process reconciliation" do
    it "fails startup immediately when the child exits before health check passes" do
      service = described_class.new
      env = create_env
      configure_preview(health_check: "/up")
      fixed_port(28_009)
      process = nil
      allow_any_instance_of(ProcessRunner).to receive(:start) do
        process = tracked_process(env, finished_at: Time.current, outcome: "failed", exit_status: 1)
        ProcessRunner::BackgroundHandle.find(process.id)
      end

      poll_once(service)

      expect(env.reload).to have_attributes(state: "failed", failed_phase: "boot")
      expect(process.reload.outcome).to eq("failed")
      expect(WebMock).not_to have_requested(:get, "http://127.0.0.1:28009/up")
    end

    it "fails an active preview when its SpawnedProcess is finalized elsewhere" do
      service = described_class.new
      env = create_env(state: "running", port: 28_009)
      tracked_process(env, finished_at: Time.current, outcome: "orphaned")

      poll_once(service)

      expect(env.reload).to have_attributes(state: "failed", failed_phase: "runtime")
      expect(env.error_message).to include("orphaned")
    end

    it "reattaches a durable handle after a service restart" do
      env = create_env(state: "running", port: 28_009)
      process = tracked_process(env)

      poll_once(described_class.new) do
        expect(env.reload).to be_running
        process.update!(finished_at: Time.current, outcome: "succeeded")
      end

      expect(env.reload).to be_stopped
    end

    it "stops a live preview through a handle restored after service restart" do
      env = create_env(state: "running", port: 28_009)
      handle = start_preview_process(env)
      env.begin_stopping! && env.save!

      run_polls(described_class.new,
        lambda {
          expect(handle.spawned_process).to be_kill_requested
          expect(handle.finalize(timeout: 60)).to be_operator_killed
        },
        lambda {
          expect(env.reload).to be_stopped, "the service must reconcile the stopped preview before shutdown"
          expect(ProcessRunner::BackgroundHandle.find(handle.spawned_process_id)).not_to be_alive
        })
    ensure
      handle&.cancel!&.finalize
    end

    it "treats an operator kill as an explicit stop" do
      service = described_class.new
      env = create_env(state: "running", port: 28_009)
      tracked_process(env, finished_at: Time.current, outcome: "operator_killed")

      poll_once(service)

      expect(env.reload).to be_stopped
    end
  end

  def start_preview_process(env)
    ProcessRunner.new(env: {}, command: [ "sleep", "60" ], mounts: ProcessRunner.mounts(workspace_path),
      network: "prepare", timeout: 120, kind: "preview", job: env.job,
      resource_attribution: { preview_environment_id: env.id, port: env.port }).start
  end

  describe "graceful shutdown" do
    it "cancels all children through ProcessRunner handles on shutdown" do
      env = create_env(state: "running", port: 28_007)
      handle = start_preview_process(env)

      poll_once(described_class.new) { expect(handle.spawned_process).not_to be_kill_requested }

      expect(handle.spawned_process).to be_finished
      expect(handle.finalize).to be_operator_killed
      expect(env.reload).to be_stopped
    ensure
      handle&.cancel!&.finalize
    end

    it "cleans up the preview database before deleting its workspace" do
      env = create_env(state: "running", port: 28_007)
      process = tracked_process(env)
      configure_preview
      Dir.mktmpdir do |dir|
        marker = File.join(dir, "cleaned")
        config = PreviewCommandSource.new(workspace_path).resolve
        allow_any_instance_of(PreviewCommandSource).to receive(:resolve)
          .and_return(config.with(cleanup_command: "test -f .syrus.yml && touch #{Shellwords.escape(marker)}"))

        poll_once(described_class.new) { process.update!(finished_at: Time.current, outcome: "succeeded") }

        expect(File).to exist(marker)
        expect(Dir).not_to exist(workspace_path)
        expect(env.reload).to be_stopped
      end
    end
  end
end
