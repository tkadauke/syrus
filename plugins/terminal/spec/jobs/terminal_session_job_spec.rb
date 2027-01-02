require "rails_helper"
require "pty"
require_relative "../support/terminal_fixtures"

RSpec.describe TerminalSessionJob, type: :job do
  include TerminalFixtures
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }

  it "enqueues on the terminal plugin queue" do
    expect {
      described_class.perform_later(123)
    }.to have_enqueued_job(described_class).with(123).on_queue("plugin_terminal")
  end

  before do
    # Stop at the OS boundary so the real relay can publish its address without launching a shell.
    allow(PTY).to receive(:spawn)
  end

  let(:runtime_session) do
    RuntimeSession.create!(
      repository: Factories.repository(user: user),
      workspace_ref: Rails.root.to_s,
      provider_key: "cli_tui",
      display_name: "Terminal review",
      state: "starting"
    )
  end

  def runtime_provider(&environment)
    provider = Class.new do
      include Syrus::Plugin::RuntimeSessionProvider
      define_method(:environment_for_terminal, &environment)
    end
    allow(RuntimeSessionProviders).to receive(:for).and_call_original
    allow(RuntimeSessionProviders).to receive(:for).with("cli_tui").and_return(provider)
  end

  def forward_terminal_environment
    allow(ProcessRunner).to receive(:forwarded_env).and_wrap_original do |forward, *args, **options|
      forward.call(*args, **options).merge("TERM" => "xterm-256color")
    end
  end

  it "does not open a shell after an ended session is removed before dispatch" do
    session = terminal_session(finished_at: Time.current)
    session.destroy!
    described_class.perform_now(session.id)
    expect(PTY).not_to have_received(:spawn)
  end

  it "starts a bash terminal relay for a running session" do
    session = terminal_session
    forward_terminal_environment

    described_class.perform_now(session.id)

    expect(PTY).to have_received(:spawn).with(hash_including("TERM" => "xterm-256color"), "bash", hash_including(chdir: session.working_directory))
    expect(session.reload.relay_started_at).to be_present
    expect(session).to be_relay_ready
  end

  it "merges environment from the explicitly scoped runtime-session provider" do
    session = terminal_session
    forward_terminal_environment
    runtime_provider { |runtime| { "APP_MODE" => "review", "RUNTIME_ID" => runtime.id.to_s } }

    described_class.perform_now(session.id, runtime_session_id: runtime_session.id, provider_key: "cli_tui")

    expect(PTY).to have_received(:spawn).with(
      hash_including("TERM" => "xterm-256color", "APP_MODE" => "review", "RUNTIME_ID" => runtime_session.id.to_s),
      "bash", hash_including(chdir: session.working_directory)
    )
  end

  it "does not resolve a runtime provider for an ordinary operator terminal" do
    session = terminal_session
    allow(RuntimeSessionProviders).to receive(:for).and_call_original

    described_class.perform_now(session.id)

    expect(session.reload).to be_relay_ready
    expect(RuntimeSessionProviders).not_to have_received(:for)
  end

  it "finishes the terminal and fails the runtime session when environment resolution fails" do
    session = terminal_session
    error = RuntimeSessionProviders::ConfigurationError.new("visual-review environment input run_api_credential is unavailable")
    runtime_provider { |_runtime| raise error }

    described_class.perform_now(session.id, runtime_session_id: runtime_session.id, provider_key: "cli_tui")

    expect(PTY).not_to have_received(:spawn)
    expect(session.reload).to have_attributes(outcome: "exited", finished_at: be_present, relay_started_at: nil)
    expect(runtime_session.reload).to have_attributes(
      state: "failed", last_error: a_string_including(error.class.name, error.message)
    )
  end

  it "does not start a relay for a finished session" do
    session = terminal_session(finished_at: Time.current, outcome: "exited")

    described_class.perform_now(session.id)

    expect(PTY).not_to have_received(:spawn)
    expect(session.reload.relay_started_at).to be_nil
  end

  it "finishes the session without a relay when the working directory is missing" do
    session = terminal_session(working_directory: "/nonexistent/terminal/dir")

    described_class.perform_now(session.id)

    expect(PTY).not_to have_received(:spawn)
    expect(session.reload.relay_started_at).to be_nil
    expect(session.outcome).to eq("exited")
    expect(session.finished_at).to be_present
  end

  it "does not overwrite a killed outcome when the session finishes before finalization" do
    session = terminal_session(working_directory: "/nonexistent/terminal/dir")
    allow(Dir).to receive(:exist?).and_call_original
    allow(Dir).to receive(:exist?).with(session.working_directory) do
      Terminal::KillSession.call(session)
      false
    end

    described_class.perform_now(session.id)

    expect(PTY).not_to have_received(:spawn)
    expect(session.reload.relay_started_at).to be_nil
    expect(session.outcome).to eq("killed")
  end
end
