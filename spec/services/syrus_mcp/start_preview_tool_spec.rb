require "rails_helper"

RSpec.describe Mcp::Tools::StartPreviewTool do
  let(:run)            { Factories.job.initial_run }
  let(:workspace_path) { WorkflowWorkspace.path_for(run.step.workflow).to_s }
  let(:launcher)       { PreviewProcessLauncher.new(workspace_path, run: run) }

  let(:preview_config) do
    PreviewCommandSource::Config.new(
      start_command_for: ->(port:) { "bin/rails server -p #{port}" },
      setup_commands:    [],
      seed_command:      nil,
      health_check_path: "/health",
      log_paths:         [ "log/development.log" ],
      env:               {},
      unset_env:         []
    )
  end

  def call(port: 3001)
    described_class.call(port: port, server_context: { run: run })
  end

  def process_result(exit_status: 0, timed_out: false, operator_killed: false)
    ProcessRunner::Result.new(
      exit_status: exit_status,
      timed_out: timed_out,
      stopped: false,
      silent_timed_out: false,
      operator_killed: operator_killed,
      aliveness_failed: false,
      duration_s: 0.1,
      spawned_process_id: nil
    )
  end

  before do
    Mcp::Tools::AgentPreviewRegistry.reset!
    allow(TcpPortAvailability).to receive(:available?).and_return(true)
    allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: nil).and_return(double(resolve: preview_config))
    allow(PreviewProcessLauncher).to receive(:new).and_call_original
    allow(PreviewProcessLauncher).to receive(:new).with(workspace_path, project_id: nil, run: run).and_return(launcher)
    allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **args|
      next original.call(**args) unless args[:timeout] == 24.hours

      port = args.fetch(:env).fetch("PORT").to_i
      pid = if args.fetch(:mounts).workdir.end_with?("apps/web")
        2222
      elsif port == 4000
        9999
      else
        12_345
      end
      args[:on_output_chunk]&.call("Vite failed to bind fixed port 5173")
      process = SpawnedProcess.create!(
        kind: "preview", command: args[:display_command], workdir: args.fetch(:mounts).workdir,
        hostname: "test-worker", started_at: Time.current, pid: pid
      )
      handle = instance_double(ProcessRunner::BackgroundHandle,
        pid: pid, spawned_process_id: process.id, spawned_process: process,
        alive?: true, cancel!: nil, finalize: process_result(operator_killed: true))
      allow(ProcessRunner::BackgroundHandle).to receive(:find).with(process.id).and_return(handle)
      instance_double(ProcessRunner, start: handle)
    end
  end

  after { Mcp::Tools::AgentPreviewRegistry.reset! }

  context "when health check passes immediately" do
    before do
      allow(Process).to receive(:spawn).and_return(12345)
      allow(launcher).to receive(:http_ok?).and_return(true)
    end

    it "returns the local URL and PID" do
      response = call
      expect(response).not_to be_error
      payload = JSON.parse(response.content.first[:text])
      expect(payload).to eq("url" => "http://localhost:3001", "pid" => 12345)
    end

    it "registers the process in the registry" do
      call
      expect(Mcp::Tools::AgentPreviewRegistry.get(run.id)).to include(pid: 12345, port: 3001, spawned_process_id: be_present)
    end

    it "writes a JobLog audit line" do
      expect { call }.to change { run.job_logs.count }.by(1)
      expect(run.job_logs.last.chunk).to include("[mcp] start_preview", "pid=12345", "port=3001")
    end

    it "accepts a custom port" do
      allow(Process).to receive(:spawn).and_return(9999)
      response = call(port: 4000)
      payload  = JSON.parse(response.content.first[:text])
      expect(payload).to eq("url" => "http://localhost:4000", "pid" => 9999)
    end

    it "builds the start command with the requested port" do
      expect(ProcessRunner).to receive(:new).with(hash_including(
        command: [ "bash", "-c", "bin/rails server -p 3001" ],
        display_command: "bin/rails server -p 3001"
      ))
      call
    end

    it "passes PORT env var and pgroup: true to spawn" do
      expect(ProcessRunner).to receive(:new).with(hash_including(
        env: hash_including(
          "PORT" => "3001",
          "BUNDLE_PATH" => File.join(workspace_path, ".syrus/deps/bundle"),
          "BUNDLE_APP_CONFIG" => File.join(workspace_path, ".syrus/deps/bundle-config")
        ),
        mounts: ProcessRunner.mounts(workspace_path, read_write: workspace_path)
      ))
      call
    end

    it "passes configured preview env to spawn" do
      preview_config = PreviewCommandSource::Config.new(
        start_command_for: ->(port:) { "bin/rails server -p #{port}" },
        setup_commands:    [],
        seed_command: nil,
        health_check_path: "/health",
        log_paths: [],
        env: { "RAILS_ENV" => "development" },
        unset_env: [ "DATABASE_URL" ]
      )
      allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: nil).and_return(double(resolve: preview_config))

      expect(ProcessRunner).to receive(:new).with(hash_including(
        env: hash_including("DATABASE_URL" => nil, "RAILS_ENV" => "development", "PORT" => "3001")
      ))
      call
    end
  end

  context "when a preview is already running for this run" do
    before { Mcp::Tools::AgentPreviewRegistry.register(key: run.id, pid: 9999, port: 3001) }

    it "returns the existing URL and PID without spawning again" do
      expect(Process).not_to receive(:spawn)
      response = call
      expect(response).not_to be_error
      payload = JSON.parse(response.content.first[:text])
      expect(payload).to eq("url" => "http://localhost:3001", "pid" => 9999)
    end

    it "does not write a JobLog audit line for a reused preview" do
      expect { call }.not_to change { run.job_logs.count }
    end
  end

  # Regression: visual review starts a Runtime Session for the app before the
  # reviewer runs. The reviewer's start_preview then launched a second copy in
  # the same checkout, which deleted the running server's built assets and
  # failed on the held pid file, leaving the session's app on its loading
  # screen. Every such review was reported as blocked and skipped.
  context "when a Runtime Session of this run already serves the app" do
    let!(:session) do
      RuntimeSession.create!(
        repository: run.job.repository, job: run.job, workflow: run.workflow, run: run,
        workspace_ref: workspace_path, provider_key: "browser", display_name: "Browser UI",
        state: "running", capabilities: {},
        metadata: { "url" => "http://localhost:3001", "port" => 3001, "pid" => 4242, "workspace_ref" => workspace_path }
      )
    end

    it "returns the session's app instead of starting a second preview" do
      allow(TcpPortAvailability).to receive(:available?).with(3001).and_return(false)
      expect(PreviewProcessLauncher).not_to receive(:new)

      response = call

      expect(response).not_to be_error
      payload = JSON.parse(response.content.first[:text])
      expect(payload).to include("url" => "http://localhost:3001", "pid" => 4242, "runtime_session" => "Browser UI")
    end

    it "starts a preview when nothing listens on the session's port any more" do
      allow(Process).to receive(:spawn).and_return(12_345)
      allow(launcher).to receive(:http_ok?).and_return(true)

      response = call

      expect(response).not_to be_error
      expect(JSON.parse(response.content.first[:text])).not_to have_key("runtime_session")
    end

    it "ignores a stopped session" do
      session.update!(state: "stopped")
      allow(TcpPortAvailability).to receive(:available?).with(3001).and_return(false)

      response = call

      # Not reused: the launch runs, and finds the port taken.
      expect(response).to be_error
      expect(response.content.first[:text]).to include("already in use")
    end

    it "does not hand a subdirectory project the workspace-root session" do
      run.step.workflow.set_artifact!("visual_review_preview_projects", [
        { "id" => "web", "label" => "Web", "path" => "apps/web", "owner_config_path" => "apps/web/.syrus.yml" }
      ])
      allow(TcpPortAvailability).to receive(:available?).with(3001).and_return(false)
      web_launcher = PreviewProcessLauncher.new(workspace_path, project_id: "web", run: run)
      allow(web_launcher).to receive(:http_ok?).and_return(true)
      allow(PreviewProcessLauncher).to receive(:new).with(workspace_path, project_id: "web", run: run).and_return(web_launcher)
      allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: "web").and_return(double(resolve: preview_config))

      response = call

      expect(response).to be_error
      expect(response.content.first[:text]).to include("already in use")
    end
  end

  context "when the visual review prepared the preview before invoking the agent" do
    before do
      run.step.workflow.set_artifact!("visual_review_preview_preparations", [
        { "run_id" => run.id, "project_id" => nil, "prepared_at" => Time.current.iso8601 }
      ])
      allow(Process).to receive(:spawn).and_return(12345)
      allow(launcher).to receive(:http_ok?).and_return(true)
    end

    it "starts the server without repeating setup or seed" do
      expect(launcher).not_to receive(:prepare!)

      expect(call).not_to be_error
    end
  end

  context "when no preview config is configured" do
    before { allow(PreviewCommandSource).to receive(:new).and_return(double(resolve: nil)) }

    it "returns an error" do
      response = call
      expect(response).to be_error
      expect(response.content.first[:text]).to include("no preview command configured")
    end
  end

  context "when spawning fails after the database was prepared" do
    let(:preview_config) do
      PreviewCommandSource::Config.new(
        start_command_for: ->(port:) { "bin/rails server -p #{port}" },
        setup_commands: [],
        seed_command: "bin/rails db:create db:migrate db:seed",
        health_check_path: "/health",
        log_paths: [],
        env: {},
        unset_env: [],
        cleanup_command: "bin/rails db:drop"
      )
    end

    before do
      run.step.workflow.set_artifact!("visual_review_preview_preparations", [
        { "run_id" => run.id, "project_id" => nil, "prepared_at" => Time.current.iso8601 }
      ])
      allow(launcher).to receive(:spawn_app).and_raise(Errno::ENOENT, "missing executable")
    end

    it "cleans up the provisioned database and returns a launch error" do
      cleanup_runner = double(run: process_result)
      expect(ProcessRunner).to receive(:new).with(hash_including(
        command: [ "bash", "-c", "bin/rails db:drop" ]
      )).and_return(cleanup_runner)

      response = call

      expect(response).to be_error
      expect(response.content.first[:text]).to include("missing executable")
      expect(Mcp::Tools::AgentPreviewRegistry.get(run.id)).to be_nil
    end
  end

  context "when the run has no step" do
    before { run.update_columns(step_id: nil) }

    it "returns an error" do
      response = call
      expect(response).to be_error
      expect(response.content.first[:text]).to include("no workflow workspace found")
    end
  end

  context "when the health check times out" do
    let(:preview_config) do
      PreviewCommandSource::Config.new(
        start_command_for: ->(port:) { "bin/rails server -p #{port}" },
        setup_commands:    [],
        seed_command:      nil,
        health_check_path: "/health",
        health_check_timeout_seconds: 1,
        log_paths:         [ "log/development.log" ],
        env:               {},
        unset_env:         []
      )
    end

    before do
      allow(launcher).to receive(:sleep) { travel 2.seconds }
      allow(Process).to receive(:spawn) do |*, **options|
        options.fetch(:out).puts("Vite failed to bind fixed port 5173")
        12345
      end
      allow(launcher).to receive(:http_ok?).and_return(false)
    end

    it "returns diagnostic timeout evidence without dumping full logs" do
      response = call
      expect(response).to be_error
      expect(response.content.first[:text]).to include(
        "preview health check timed out after 1s",
        "health check: http://127.0.0.1:3001/health (path /health)",
        "start command: bin/rails server -p 3001",
        "configured app logs: log/development.log",
        "Use read_preview_log",
        "recent startup output:",
        "Vite failed to bind fixed port 5173"
      )
      expect(response.content.first[:text]).to include(File.join(workspace_path, ".syrus/preview/startup-#{run.id}.log"))
    end

    it "removes the process from the registry after timeout" do
      call
      expect(Mcp::Tools::AgentPreviewRegistry.get(run.id)).to be_nil
    end

    it "calls AgentPreviewRegistry.kill to stop the orphaned process" do
      expect(Mcp::Tools::AgentPreviewRegistry).to receive(:kill).with(run.id).and_call_original
      call
    end

    context "when the start command contains credentials" do
      let(:preview_config) do
        PreviewCommandSource::Config.new(
          start_command_for: ->(port:) { "git clone https://x-access-token:github_pat_secret123@github.com/acme/app.git && GITHUB_TOKEN=ghp_secret bin/rails server -p #{port}" },
          setup_commands:    [],
          seed_command:      nil,
          health_check_path: "/health",
          health_check_timeout_seconds: 1,
          log_paths:         [ "log/development.log" ],
          env:               {},
          unset_env:         []
        )
      end

      it "redacts shared command secret patterns in the timeout message" do
        response = call

        expect(response.content.first[:text]).to include("https://x-access-token:[REDACTED]@github.com/acme/app.git")
        expect(response.content.first[:text]).not_to include("github_pat_secret123")
        expect(response.content.first[:text]).not_to include("ghp_secret")
      end
    end
  end

  context "when a seed command is configured" do
    let(:preview_config) do
      PreviewCommandSource::Config.new(
        start_command_for: ->(port:) { "bin/rails server -p #{port}" },
        setup_commands:    [],
        seed_command:      "bin/rails db:seed",
        health_check_path: "/",
        log_paths:         [],
        env:               {},
        unset_env:         []
      )
    end

    before do
      allow(Process).to receive(:spawn).and_return(1111)
      allow(launcher).to receive(:http_ok?).and_return(true)
    end

    it "runs the configured seed command" do
      expect(ProcessRunner).to receive(:new).with(hash_including(
        env: hash_including("BUNDLE_PATH" => File.join(workspace_path, ".syrus/deps/bundle")),
        command: [ "bash", "-c", "bin/rails db:seed" ],
        mounts: ProcessRunner.mounts(workspace_path, read_write: workspace_path)
      )).and_return(double(run: process_result))
      call
    end

    it "passes configured preview env to the seed command" do
      preview_config = PreviewCommandSource::Config.new(
        start_command_for: ->(port:) { "bin/rails server -p #{port}" },
        setup_commands:    [],
        seed_command: "bin/rails db:seed",
        health_check_path: "/",
        log_paths: [],
        env: { "RAILS_ENV" => "development" },
        unset_env: [ "DATABASE_URL" ]
      )
      allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: nil).and_return(double(resolve: preview_config))

      expect(ProcessRunner).to receive(:new).with(hash_including(
        env: hash_including("DATABASE_URL" => nil, "RAILS_ENV" => "development"),
        command: [ "bash", "-c", "bin/rails db:seed" ]
      )).and_return(double(run: process_result))
      call
    end

    it "returns an error when the seed step fails" do
      allow(ProcessRunner).to receive(:new).and_return(double(run: process_result(exit_status: 1)))
      response = call
      expect(response).to be_error
      expect(response.content.first[:text]).to include("preview seed failed", "bin/rails db:seed")
    end
  end

  context "when setup commands are configured" do
    let(:preview_config) do
      PreviewCommandSource::Config.new(
        start_command_for: ->(port:) { "bin/rails server -p #{port}" },
        setup_commands:    [ "bundle install" ],
        seed_command:      nil,
        health_check_path: "/",
        log_paths:         [],
        env:               { "RAILS_ENV" => "development" },
        unset_env:         []
      )
    end

    before do
      allow(Process).to receive(:spawn).and_return(1111)
      allow(launcher).to receive(:http_ok?).and_return(true)
    end

    it "runs setup before spawning the preview process" do
      expect(ProcessRunner).to receive(:new).with(hash_including(
        env: hash_including("RAILS_ENV" => "development", "BUNDLE_PATH" => File.join(workspace_path, ".syrus/deps/bundle")),
        command: [ "bash", "-c", "bundle install" ]
      )).and_return(double(run: process_result))

      call
    end

    it "returns an error when setup fails" do
      allow(ProcessRunner).to receive(:new).and_return(double(run: process_result(exit_status: 42)))

      response = call

      expect(response).to be_error
      expect(response.content.first[:text]).to include("preview setup failed", "bundle install")
      expect(Process).not_to have_received(:spawn)
    end
  end

  context "with affected visual review preview projects" do
    before do
      run.step.workflow.set_artifact!("visual_review_preview_projects", [
        {
          "id" => "web",
          "label" => "Web",
          "path" => "apps/web",
          "owner_config_path" => "apps/web/.syrus.yml"
        }
      ])
      allow(Process).to receive(:spawn).and_return(2222)
      web_launcher = PreviewProcessLauncher.new(workspace_path, project_id: "web", run: run)
      allow(web_launcher).to receive(:http_ok?).and_return(true)
      allow(PreviewProcessLauncher).to receive(:new).with(workspace_path, project_id: "web", run: run).and_return(web_launcher)
      allow(PreviewCommandSource).to receive(:new).with(workspace_path, project_id: "web").and_return(double(resolve: preview_config))
    end

    it "selects the single affected project when project_id is omitted" do
      response = call

      expect(response).not_to be_error
      payload = JSON.parse(response.content.first[:text])
      expect(payload).to include("project_id" => "web", "pid" => 12_345)
      expect(Mcp::Tools::AgentPreviewRegistry.get("#{run.id}:web")).to include(pid: 12_345, port: 3001, spawned_process_id: be_present)
    end

    it "requires explicit project_id when multiple projects are affected" do
      run.step.workflow.set_artifact!("visual_review_preview_projects", [
        { "id" => "web", "label" => "Web" },
        { "id" => "admin", "label" => "Admin" }
      ])

      response = call

      expect(response).to be_error
      expect(response.content.first[:text]).to include("multiple affected preview projects")
    end

    it "rejects a project that is not affected by the visual review" do
      response = described_class.call(port: 3001, project_id: "api", server_context: { run: run })

      expect(response).to be_error
      expect(response.content.first[:text]).to include("is not an affected preview project")
    end
  end
end
