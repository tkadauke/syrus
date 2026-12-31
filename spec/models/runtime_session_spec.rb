require "rails_helper"

RSpec.describe RuntimeSession, type: :model do
  let_it_be(:repository) { Factories.repository }

  def build_session(**attrs)
    described_class.create!({
      repository: repository,
      workspace_ref: "workspace-#{SecureRandom.hex(4)}",
      provider_key: "browser",
      display_name: "Browser"
    }.merge(attrs))
  end

  it "defaults to the starting state" do
    session = build_session
    expect(session.state).to eq("starting")
  end

  it "defaults capabilities and metadata to an empty hash" do
    session = build_session
    expect(session.capabilities).to eq({})
    expect(session.metadata).to eq({})
  end

  it "accepts all known states" do
    RuntimeSession::STATES.each do |state|
      session = described_class.new(
        repository: repository,
        workspace_ref: "workspace",
        provider_key: "browser",
        display_name: "Browser",
        state: state
      )
      expect(session).to be_valid
    end
  end

  it "rejects unknown states" do
    session = described_class.new(
      repository: repository,
      workspace_ref: "workspace",
      provider_key: "browser",
      display_name: "Browser",
      state: "materializing"
    )
    expect(session).not_to be_valid
  end

  it "requires workspace_ref, provider_key, and display_name" do
    session = described_class.new(repository: repository)
    expect(session).not_to be_valid
    expect(session.errors.attribute_names).to include(:workspace_ref, :provider_key, :display_name)
  end

  it "allows optional chat_session, job, workflow, and run associations" do
    session = build_session
    expect(session.chat_session).to be_nil
    expect(session.job).to be_nil
    expect(session.workflow).to be_nil
    expect(session.run).to be_nil
  end

  it "associates with a chat_session, job, workflow, and run when given" do
    job = Factories.job(repository: repository)
    chat = ChatSession.create!(user: repository.user)
    workflow = job.workflows.first
    run = job.runs.first

    session = build_session(chat_session: chat, job: job, workflow: workflow, run: run)

    expect(session.chat_session).to eq(chat)
    expect(session.job).to eq(job)
    expect(session.workflow).to eq(workflow)
    expect(session.run).to eq(run)
  end

  it "rejects execution associations from different ownership graphs" do
    job = Factories.job(repository: repository)
    other_job = Factories.job(repository: repository)

    session = described_class.new(
      repository:, job:, workflow: other_job.workflows.first, run: other_job.runs.first,
      workspace_ref: "cross-owned", provider_key: "browser", display_name: "Browser"
    )

    expect(session).not_to be_valid
    expect(session.errors.where(:workflow, :runtime_job_mismatch)).to be_present
    expect(session.errors.where(:run, :runtime_job_mismatch)).to be_present
  end

  describe "#active?" do
    it "is true for non-terminal states" do
      expect(build_session(state: "running")).to be_active
    end

    it "is false for failed or stopped states" do
      expect(build_session(state: "failed")).not_to be_active
      expect(build_session(state: "stopped")).not_to be_active
    end
  end

  describe ".active scope" do
    it "excludes failed and stopped sessions" do
      running = build_session(state: "running")
      failed = build_session(state: "failed")
      stopped = build_session(state: "stopped")

      expect(described_class.active).to include(running)
      expect(described_class.active).not_to include(failed, stopped)
    end
  end

  describe ".primary scope" do
    it "returns only primary sessions" do
      primary = build_session(primary: true)
      secondary = build_session(primary: false)

      expect(described_class.primary).to include(primary)
      expect(described_class.primary).not_to include(secondary)
    end
  end

  describe ".for_provider scope" do
    it "filters by provider_key" do
      browser_session = build_session(provider_key: "browser")
      other_session = build_session(provider_key: "ios_simulator")

      expect(described_class.for_provider("browser")).to include(browser_session)
      expect(described_class.for_provider("browser")).not_to include(other_session)
    end
  end

  describe "#active_agent_input_lease / #agent_input_lease_active?" do
    it "is nil/false with no leases" do
      session = build_session

      expect(session.active_agent_input_lease).to be_nil
      expect(session.agent_input_lease_active?).to be false
    end

    it "finds the agent's active input lease, ignoring other modes" do
      session = build_session
      RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "build")
      lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")

      expect(session.active_agent_input_lease).to eq(lease)
      expect(session.agent_input_lease_active?).to be true
    end

    it "ignores a user-held input lease" do
      session = build_session
      RuntimeControlLease.acquire!(runtime_session: session, owner: "user", mode: "input")

      expect(session.agent_input_lease_active?).to be false
    end

    it "ignores a released agent input lease" do
      session = build_session
      RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input").release!

      expect(session.agent_input_lease_active?).to be false
    end
  end

  it "clears its relay byte channel when the session finishes" do
    session = build_session(
      state: "running",
      metadata: { described_class::RELAY_WORKER_METADATA_KEY => "worker-1" }
    )
    RuntimeRelay::ByteChannel.append(session.relay_worker_key, session.id, "runtime output")

    session.update!(state: "stopped")

    expect(RuntimeRelay::ByteChannel.read(session.relay_worker_key, session.id)[:chunks]).to be_empty
  end
end
