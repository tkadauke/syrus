require "rails_helper"

RSpec.describe RuntimeTerminal::Provider do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let_it_be(:runtime_session) do
    RuntimeSession.create!(
      repository: repository,
      chat_session: chat_session,
      workspace_ref: "/workspace/chat-1",
      provider_key: "cli_tui",
      display_name: "Terminal",
      state: "starting"
    )
  end
  let(:provider) { described_class.new }

  after do
    described_class.reset_relay_clients!
  end

  describe ".provider_key and .display_name" do
    it "identifies itself as DOC-17's CLI/TUI provider" do
      expect(described_class.provider_key).to eq("cli_tui")
      expect(described_class.display_name).to eq("Terminal")
      expect(described_class.visual_review_start_required?).to be true
    end
  end

  it "keeps managed shells out of Terminal Actions even after the adapter is disabled" do
    PluginRecord.find_or_create_by!(name: "terminal").update!(enabled: true, disableable: true)
    adapter = PluginRecord.find_or_create_by!(name: "runtime_terminal")
    adapter.update!(enabled: true, disableable: true)
    shell = Terminal::Session.create!(user:, name: "Managed", working_directory: "/app", started_at: Time.current)
    RuntimeTerminal::SessionLink.create!(runtime_session:, terminal_session: shell)
    expect(Terminal::SessionActions.scope(user)).not_to include(shell)
    adapter.update!(enabled: false)
    shell.update!(finished_at: Time.current)
    expect(Terminal::SessionActions.scope(user)).not_to include(shell)
  end

  describe ".detect" do
    it "does not auto-detect until repository runtime config exists" do
      expect(described_class.detect(repository, workspace_path: "/workspace/chat-1")).to be false
    end
  end

  describe ".capabilities" do
    it "advertises terminal input and authoritative screen inspection capabilities" do
      expect(described_class.capabilities(repository, {})).to include(
        stream: "none",
        input: a_collection_including(*%w[keyboard stdin pointer resize]),
        inspect: a_collection_including(*%w[screen scrollback]),
        build: [ "none" ],
        artifacts: a_collection_including(*%w[screenshots logs])
      )
    end
  end

  describe "#environment_for_terminal" do
    it "resolves the environment for the supplied owning runtime session" do
      runtime_session.update!(metadata: { "visual_review_target" => { "environment" => { "static" => { "APP_MODE" => "review" } } } })

      expect(provider.environment_for_terminal(runtime_session)).to eq("APP_MODE" => "review")
    end
  end

  describe "#snapshot" do
    it "renders the authoritative screen and files it as the Runtime Session's latest chat frame" do
      relay = RuntimeTerminalFakeRelay.new(replay: "\e[?1049h\e[48;2;1;2;3m┌─┐\n│界│")
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      result = provider.snapshot(runtime_session.id, checkpoint_label: "menu open")

      runtime_session.reload
      document = Document.find(result.fetch(:document_id))
      expect(result).to include(
        kind: "terminal_screenshot",
        artifact_type: "screenshot",
        runtime_session_id: runtime_session.id,
        screen_generation: 1,
        rows: 24,
        columns: 80,
        viewport: { width: 80, height: 24 },
        checkpoint_label: "menu open",
        provider_key: "cli_tui",
        latest_frame_url: "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}/frame"
      )
      expect(document).to have_attributes(title: "Terminal — menu open", content_type: "image/png")
      expect(document.file.download).to start_with("\x89PNG\r\n\x1a\n".b)
      expect(chat_session.chat_attachments.find_by(attachable: document)).to be_present
      expect(runtime_session.metadata["latest_frame_document_id"]).to eq(document.id)
      expect(runtime_session.latest_frame_at).to be_present
    ensure
      relay&.stop
    end

    it "persists a labeled full-color workflow screenshot with Run provenance" do
      job = Factories.job(repository: repository, user: user)
      run = job.runs.last
      workflow_session = RuntimeSession.create!(
        repository: repository, job: job, workflow: run.workflow, run: run,
        workspace_ref: "/workspace/review", provider_key: "cli_tui",
        display_name: "Terminal review", state: "running",
        metadata: { "visual_review_target" => { "name" => "CLI TUI" } }
      )
      relay = RuntimeTerminalFakeRelay.new(replay: "\e[48;2;12;34;56m full color \e[0m\n")
      terminal_session = Terminal::Session.create!(
        user: user, workflow: run.workflow, name: "Runtime Terminal",
        working_directory: workflow_session.workspace_ref, relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: workflow_session, terminal_session: terminal_session)

      result = provider.snapshot(workflow_session.id, checkpoint_label: "inbox loaded")

      artifact = run.workflow.reload.artifact("typed_artifacts").find { |entry| entry["type"] == result.fetch(:document_id) }
      expect(result).to include(title: "Terminal — inbox loaded", checkpoint_label: "inbox loaded")
      expect(artifact).to include(
        "title" => "Terminal — inbox loaded",
        "original_type" => "visual_review_terminal_screenshot",
        "run_id" => run.id,
        "step_id" => run.step_id
      )
      expect(run.workflow.visual_artifact_for(result.fetch(:document_id)).download).to start_with("\x89PNG\r\n\x1a\n".b)
    ensure
      relay&.stop
    end

    it "fails a capture after the bounded relay-ready timeout" do
      stub_const("RuntimeTerminal::Provider::RELAY_ADDRESS_TIMEOUT", 0.seconds)
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect do
        expect { provider.snapshot(runtime_session.id) }
          .to raise_error(RuntimeTerminal::RelayClient::ConnectionError)
      end.not_to change(chat_session.chat_attachments, :count)
      expect(runtime_session.reload.latest_frame_url).to be_nil
    end
  end

  describe "#start_session" do
    it "creates and maps a Terminal::Session for the chat workspace and enqueues the terminal job" do
      metadata = nil
      expect do
        metadata = provider.start_session(
          runtime_session.workspace_ref,
          runtime_session: runtime_session,
          chat_session: chat_session
        )
      end.to have_enqueued_job(TerminalSessionJob).on_queue("chat")

      terminal_session = Terminal::Session.find(metadata.fetch(:terminal_session_id))
      expect(terminal_session).to have_attributes(
        user_id: user.id,
        workflow_id: nil,
        name: "Runtime Terminal",
        working_directory: "/workspace/chat-1",
        outcome: nil
      )
      expect(terminal_session.started_at).to be_present
      expect(RuntimeTerminal::SessionLink.find_by!(runtime_session: runtime_session).terminal_session)
        .to eq(terminal_session)
    end

    it "pins a workflow-owned visual-review session to the prepared workspace storage queue" do
      job = Factories.job(repository: repository, user: user)
      run = job.runs.last
      run.workflow.update!(worker_hostname: "worker-a", worker_storage_key: "storage-a")
      workflow_session = RuntimeSession.create!(
        repository: repository, job: job, workflow: run.workflow, run: run,
        workspace_ref: "/workspace/review", provider_key: "cli_tui",
        display_name: "Terminal review", state: "starting"
      )
      metadata = nil
      allow(provider).to receive(:sleep) do
        RuntimeTerminal::SessionLink.find_by!(runtime_session: workflow_session).terminal_session.update!(relay_address: "127.0.0.1:1234")
      end
      expect do
        metadata = provider.start_session(
          workflow_session.workspace_ref,
          runtime_session: workflow_session,
          run: run,
          user: user
        )
      end.to have_enqueued_job(TerminalSessionJob).on_queue("resume-storage-a")

      expect(Terminal::Session.find(metadata.fetch(:terminal_session_id))).to have_attributes(
        user: user,
        workflow: run.workflow,
        working_directory: "/workspace/review",
        worker_hostname: "worker-a",
        worker_storage_key: "storage-a",
        queue_name: "resume-storage-a",
        workspace_kind: "workflow"
      )
    end

    it "fails startup after the bounded relay timeout and kills the queued terminal" do
      stub_const("RuntimeTerminal::Provider::RELAY_ADDRESS_TIMEOUT", 0.seconds)
      job = Factories.job(repository: repository, user: user)
      run = job.runs.last
      run.workflow.update!(worker_hostname: "worker-a", worker_storage_key: "storage-a")
      workflow_session = RuntimeSession.create!(
        repository: repository, job: job, workflow: run.workflow, run: run,
        workspace_ref: "/workspace/review", provider_key: "cli_tui",
        display_name: "Terminal review", state: "starting"
      )

      expect do
        provider.start_session(
          workflow_session.workspace_ref,
          runtime_session: workflow_session,
          run: run,
          user: user
        )
      end.to raise_error(RuntimeSessionProviders::ConfigurationError)

      terminal_session = RuntimeTerminal::SessionLink.find_by!(runtime_session: workflow_session).terminal_session
      expect(terminal_session).to have_attributes(
        queue_name: "resume-storage-a",
        finished_at: be_present,
        outcome: "killed"
      )
    end

    it "rejects a workflow terminal when the prepared workspace has no storage affinity" do
      job = Factories.job(repository: repository, user: user)
      run = job.runs.last
      workflow_session = RuntimeSession.create!(
        repository: repository, job: job, workflow: run.workflow, run: run,
        workspace_ref: "/workspace/review", provider_key: "cli_tui",
        display_name: "Terminal review", state: "starting"
      )

      expect do
        provider.start_session(
          workflow_session.workspace_ref,
          runtime_session: workflow_session,
          run: run,
          user: user
        )
      end.to raise_error(RuntimeSessionProviders::ConfigurationError)

      expect(Terminal::Session.where(workflow: run.workflow)).to be_empty
    end

    it "records validated explicit startup dimensions for the first relay connection" do
      metadata = provider.start_session(
        runtime_session.workspace_ref,
        runtime_session: runtime_session,
        chat_session: chat_session,
        columns: 100,
        rows: 32
      )

      expect(metadata.fetch(:initial_dimensions)).to eq(cols: 100, rows: 32)
    end

    it "rejects incomplete or unsafe startup dimensions" do
      expect do
        provider.start_session(
          runtime_session.workspace_ref,
          runtime_session: runtime_session,
          chat_session: chat_session,
          columns: 100
        )
      end.to raise_error(ArgumentError)
    end
  end

  describe "#session_live?" do
    it "verifies the terminal relay can produce a semantic screen" do
      relay = RuntimeTerminalFakeRelay.new(replay: "ready\n")
      terminal_session = Terminal::Session.create!(
        user: user, workflow: nil, name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref, relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect(provider.session_live?(runtime_session.id)).to be true
    ensure
      relay&.stop
    end

    it "rejects a running database record with no provider session" do
      expect(provider.session_live?(runtime_session.id)).to be false
    end
  end

  describe "relay startup failure" do
    it "surfaces the runtime-session diagnostic when the terminal finishes before becoming ready" do
      terminal_session = Terminal::Session.create!(
        user: user,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 1.minute.ago,
        finished_at: Time.current,
        outcome: "exited"
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)
      runtime_session.update!(state: "failed", last_error: "environment input run_api_credential is unavailable")

      expect { provider.inspect(runtime_session.id) }
        .to raise_error(RuntimeSessionProviders::ConfigurationError) { |error| expect(error.message).to eq(runtime_session.last_error) }
    end
  end

  describe "#inspect" do
    it "applies explicit startup dimensions before exposing the first screen" do
      relay = RuntimeTerminalFakeRelay.new(replay: "sized\n")
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)
      runtime_session.update!(metadata: { "initial_dimensions" => { "cols" => 100, "rows" => 32 } })

      expect(provider.inspect(runtime_session.id)).to include(cols: 100, rows: 32, generation: 2)
      expect(relay.next_control).to eq("type" => "resize", "cols" => 100, "rows" => 32)
    ensure
      relay&.stop
    end

    it "returns authoritative screen state for replay and output received after connection" do
      relay = RuntimeTerminalFakeRelay.new(replay: "booted\n")
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      first = provider.inspect(runtime_session.id)
      relay.write_output("prompt> ")
      second = provider.inspect(runtime_session.id)

      expect(relay.auth_payload).to eq("token" => terminal_session.auth_token)
      expect(first).to include(kind: "terminal_screen", generation: 1)
      expect(first.fetch(:lines).first).to eq("booted")
      expect(second).to include(kind: "terminal_screen", generation: 2)
      expect(second.fetch(:lines)[1]).to eq("      prompt>")
    ensure
      relay&.stop
    end

    it "waits for TerminalSessionJob to publish the relay address before connecting" do
      relay = RuntimeTerminalFakeRelay.new(replay: "ready after reload\n")
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: nil,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      allow(provider).to receive(:sleep) { terminal_session.update!(relay_address: relay.address) }

      expect(provider.inspect(runtime_session.id).fetch(:lines).first).to eq("ready after reload")
    ensure
      relay&.stop
    end

    it "reconnects when the cached relay socket closes and the session has a new relay address" do
      first_relay = RuntimeTerminalFakeRelay.new(replay: "before restart\n")
      second_relay = nil
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: first_relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect(provider.inspect(runtime_session.id).fetch(:lines).first).to eq("before restart")

      first_relay.stop
      second_relay = RuntimeTerminalFakeRelay.new(replay: "after restart\n")
      terminal_session.update!(relay_address: second_relay.address)

      expect(provider.inspect(runtime_session.id).fetch(:lines).first).to eq("after restart")
      expect(second_relay.auth_payload).to eq("token" => terminal_session.auth_token)
    ensure
      first_relay&.stop
      second_relay&.stop
    end


    it "preserves raw scrollback as a distinct inspection mode" do
      relay = RuntimeTerminalFakeRelay.new(replay: "\e[31mraw\e[0m\n")
      terminal_session = Terminal::Session.create!(user: user, workflow: nil, name: "Runtime Terminal", working_directory: runtime_session.workspace_ref, relay_address: relay.address, started_at: 1.minute.ago)
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect(provider.inspect(runtime_session.id, mode: "scrollback")).to eq(
        kind: "terminal_scrollback", scrollback: "\e[31mraw\e[0m\n", bytes: 13
      )
    ensure
      relay&.stop
    end
  end

  describe "#input" do
    it "rejects input without an active agent control lease before connecting to the relay" do
      relay = RuntimeTerminalFakeRelay.new
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect(provider.input(runtime_session.id, { type: "stdin", data: "whoami\n" }))
        .to include(error: "lease_required")
      expect(relay.auth_payload).to be_nil
    ensure
      relay&.stop
    end

    it "writes stdin, resize, and pointer control frames to the mapped relay socket" do
      relay = RuntimeTerminalFakeRelay.new
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)
      RuntimeControlLease.acquire!(
        runtime_session: runtime_session,
        owner: "agent",
        mode: "input",
        reason: "drive terminal"
      )

      expect(provider.input(runtime_session.id, { type: "stdin", data: "whoami\n" })).to eq(delivered: true)
      expect(provider.input(runtime_session.id, { type: "resize", cols: 100, rows: 40 })).to eq(delivered: true)
      expect(provider.input(runtime_session.id, { type: "pointer", action: "click", x: 12, y: 5, button: "left" }))
        .to eq(delivered: true)

      expect(relay.next_control).to eq("type" => "input", "data" => "whoami\n")
      expect(relay.next_control).to eq("type" => "resize", "cols" => 100, "rows" => 40)
      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<0;12;5M")
      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<3;12;5m")
    ensure
      relay&.stop
    end

    def recorded_input_details(replay:, events:)
      relay = RuntimeTerminalFakeRelay.new(replay: replay)
      terminal_session = Terminal::Session.create!(
        user: user, workflow: nil, name: "Runtime Terminal", working_directory: runtime_session.workspace_ref,
        relay_address: relay.address, started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input", reason: "sign in")
      broadcasts = []
      allow(ActionCable.server).to receive(:broadcast) { |_stream, payload| broadcasts << payload }

      events.each { |event| expect(provider.input(runtime_session.id, event)).to eq(delivered: true) }
      events.size.times.map { relay.next_control }
      broadcasts.select { |payload| payload[:type] == "input" }.map { |payload| payload[:details] }
    ensure
      relay&.stop
    end

    it "records stdin typed at a password prompt as a redaction marker and length" do
      details = recorded_input_details(replay: "Password: ", events: [ { type: "stdin", data: "hunter2\n" } ])

      expect(details.sole).to include("data" => "[redacted]", "data_length" => 8, "type" => "stdin")
      expect(details.to_json).not_to include("hunter2")
    end

    it "redacts secret-looking stdin and keeps ordinary stdin readable" do
      token = "ghp_#{'b' * 36}"
      details = recorded_input_details(replay: "$ ", events: [ { type: "stdin", data: "export GITHUB_TOKEN=#{token}\n" },
                                                                { type: "stdin", data: "whoami\n" } ])

      expect(details.to_json).not_to include(token)
      expect(details.first).to include("data" => "[redacted]")
      expect(details.last).to include("data" => "whoami\n")
    end

    # Transactional specs share a pinned connection. Check it out before delivery
    # so the takeover competes for the transaction lock, even on SQLite.
    def deliver_during_takeover(event, &write)
      ready = Queue.new
      start = Queue.new
      attempts = Queue.new
      takeover = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          ready << connection.lock
          next unless start.pop

          RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session, reason: "operator takeover")
        ensure
          attempts << :finished
        end
      end
      lock = ready.pop(timeout: 60)
      expect(lock).to be_present, "takeover never checked out its connection"
      expect(lock).to be(RuntimeControlLease.connection.lock)
      allow(lock).to receive(:synchronize).and_wrap_original do |synchronize, &block|
        attempts << :attempted if Thread.current == takeover
        synchronize.call(&block)
      end

      allow_any_instance_of(RuntimeTerminal::RelayClient).to receive(:input).and_wrap_original do |original, input|
        # A reconnect retries the write under the same pending takeover.
        next write.call(original, input) if start.closed?

        expect(RuntimeControlLease.current_transaction).to be_open, "relay delivery escaped the lease transaction"
        start << true
        start.close
        expect(attempts.pop(timeout: 60)).to eq(:attempted), "takeover did not attempt the delivery lock"
        expect(takeover).to be_alive
        write.call(original, input)
      end

      result = provider.input(runtime_session.id, event)
      start.close
      Timeout.timeout(60, Timeout::Error, "takeover remained blocked after delivery") { takeover.value }
      result
    ensure
      start&.close
      takeover&.join(60)
    end

    it "serializes relay delivery with operator takeover" do
      relay = RuntimeTerminalFakeRelay.new
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input")

      result = deliver_during_takeover(type: "key", key: "Enter") { |original, event| original.call(event) }
      expect(result).to eq(delivered: true)
      expect(runtime_session.active_agent_input_lease).to be_nil
      expect(provider.input(runtime_session.id, type: "key", key: "Enter")).to include(error: "lease_required")
      expect(relay.next_control).to eq("type" => "input", "data" => "\r")
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input")
      expect(provider.input(runtime_session.id, type: "stdin", data: "sentinel")).to eq(delivered: true)
      expect(relay.next_control(timeout: 60)).to eq("type" => "input", "data" => "sentinel")
    ensure
      relay&.stop
    end

    it "releases the takeover lock when a stalled relay write times out" do
      relay = RuntimeTerminalFakeRelay.new
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)
      RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "agent", mode: "input")

      result = deliver_during_takeover(type: "key", key: "Enter") do
        raise RuntimeTerminal::RelayClient::ConnectionError, "terminal relay write timed out"
      end
      expect(result).to include(error: "connection_error", message: "terminal relay write timed out")
      expect(runtime_session.active_agent_input_lease).to be_nil
    ensure
      relay&.stop
    end
  end

  describe "#launch and #build_or_reload" do
    it "runs configured lifecycle commands without consuming the reviewer's input lease" do
      relay = RuntimeTerminalFakeRelay.new
      terminal_session = Terminal::Session.create!(
        user: user, workflow: nil, name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        relay_address: relay.address, started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect(provider.build_or_reload(runtime_session.id, command: "bin/build")).to include(delivered: true, operation: "build")
      expect(relay.next_control).to eq("type" => "input", "data" => "bin/build\n")
      expect(provider.launch(runtime_session.id, command: "bin/tui")).to include(delivered: true, operation: "launch")
      expect(relay.next_control).to eq("type" => "input", "data" => "bin/tui\n")
      expect(runtime_session.active_agent_input_lease).to be_nil
    ensure
      relay&.stop
    end
  end

  describe "#stop_session" do
    it "marks the mapped terminal session killed when it is still running" do
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect(provider.stop_session(runtime_session.id)).to be true

      expect(terminal_session.reload.outcome).to eq("killed")
      expect(terminal_session.finished_at).to be_present
    end

    it "leaves an already finished terminal session unchanged" do
      finished_at = 5.minutes.ago
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 10.minutes.ago,
        finished_at: finished_at,
        outcome: "exited"
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      provider.stop_session(runtime_session.id)

      expect(terminal_session.reload.outcome).to eq("exited")
      expect(terminal_session.finished_at.to_i).to eq(finished_at.to_i)
    end
  end

  describe "mapping cleanup" do
    before do
      PluginRecord.find_or_create_by!(name: "runtime_terminal").update!(enabled: true, disableable: true)
    end

    it "allows the runtime session to be destroyed without manual adapter cleanup" do
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect { runtime_session.destroy! }.to change(RuntimeTerminal::SessionLink, :count).by(-1)
      expect(Terminal::Session.exists?(terminal_session.id)).to be true
    end

    it "allows the owning chat session to destroy its runtime sessions" do
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect { chat_session.destroy! }.to change(RuntimeTerminal::SessionLink, :count).by(-1)
      expect(RuntimeSession.exists?(runtime_session.id)).to be false
      expect(Terminal::Session.exists?(terminal_session.id)).to be true
    end

    it "still cleans up after the adapter plugin is disabled" do
      PluginRecord.find_by!(name: "runtime_terminal").update!(enabled: false)
      terminal_session = Terminal::Session.create!(
        user: user,
        workflow: nil,
        name: "Runtime Terminal",
        working_directory: runtime_session.workspace_ref,
        started_at: 1.minute.ago
      )
      RuntimeTerminal::SessionLink.create!(runtime_session: runtime_session, terminal_session: terminal_session)

      expect { runtime_session.destroy! }.to change(RuntimeTerminal::SessionLink, :count).by(-1)
    end
  end
end
