require "rails_helper"

RSpec.describe Mcp::Tools::StopPreviewTool do
  let_it_be(:run) { Factories.job.initial_run }

  def call
    described_class.call(server_context: { run: run })
  end

  before  { Mcp::Tools::AgentPreviewRegistry.reset! }
  after   { Mcp::Tools::AgentPreviewRegistry.reset! }

  it "exposes the expected tool name" do
    expect(described_class.tool_name).to eq("stop_preview")
  end

  it "returns success" do
    response = call
    expect(response).not_to be_error
    expect(response.content.first[:text]).to eq("Preview stopped.")
  end

  it "writes a JobLog audit line" do
    expect { call }.to change { run.job_logs.where("chunk LIKE ?", "%[mcp] stop_preview%").count }.by(1)
  end

  def during_capture(key, prefixes: [], &stop)
    registry = Mcp::Tools::AgentPreviewRegistry
    registry.register(key: key, pid: 12_345, port: 3001)
    stopper = nil
    registry.while_in_use(run.id, prefixes:) do
      stopper = Thread.new(&stop)
      Timeout.timeout(60, nil, "stop never waited for the active capture") do
        Thread.pass while stopper.alive? && stopper.status != "sleep"
      end
      expect(stopper).to be_alive
      expect(registry.get(key)).to be_present
    end
    expect(stopper.join(60)).to be(stopper), "stop never resumed after capture"
    expect(registry.get(key)).to be_nil
    stopper.value
  ensure
    stopper&.join(60)
  end

  it "waits for an in-flight artifact capture before stopping the preview" do
    expect(during_capture(run.id) { call }).not_to be_error
  end

  it "waits for an in-flight artifact capture before stopping a runtime-session preview" do
    expect(during_capture("#{run.id}:runtime-session", prefixes: [ "#{run.id}:" ]) { call }).not_to be_error
  end

  it "waits for an in-flight artifact capture before stopping all previews" do
    during_capture("#{run.id}:runtime-session", prefixes: [ "#{run.id}:" ]) { Mcp::Tools::AgentPreviewRegistry.kill_all }
  end

  context "when a preview is registered" do
    let!(:spawned_process) do
      SpawnedProcess.create!(kind: "preview", command: "bin/server", hostname: "worker",
        started_at: Time.current, pid: 9999)
    end
    before do
      allow(ProcessRunner).to receive(:terminate_durable_process) { |process| process.update!(finished_at: Time.current, exit_status: 0) }
      Mcp::Tools::AgentPreviewRegistry.register(
        key: run.id, pid: 9999, port: 3001, spawned_process_id: spawned_process.id
      )
    end

    it "removes the run from the registry" do
      call
      expect(Mcp::Tools::AgentPreviewRegistry.get(run.id)).to be_nil
    end

    it "stops only this run's registered preview" do
      registry = Mcp::Tools::AgentPreviewRegistry
      registry.register(key: run.id + 1, pid: 10_000, port: 3002)
      call
      expect(registry.get(run.id)).to be_nil
      expect(registry.get(run.id + 1)).to include(pid: 10_000)
    end

    it "runs the registered resource cleanup after stopping the process" do
      stopped = false
      cleanup = -> { stopped = spawned_process.reload.finished_at.present? }
      Mcp::Tools::AgentPreviewRegistry.register(
        key: run.id, pid: 9999, port: 3001,
        spawned_process_id: spawned_process.id, cleanup: cleanup
      )

      call

      expect(stopped).to be(true)
    end

    it "requests cancellation through the durable ProcessRunner handle" do
      call

      expect(spawned_process.reload.kill_requested_at).to be_present
    end
  end

  context "when no preview is running" do
    it "is a no-op and still returns success" do
      response = nil
      expect { response = call }.not_to change(SpawnedProcess, :count)
      expect(response).not_to be_error
    end
  end
end
