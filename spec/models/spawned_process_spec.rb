require "rails_helper"

RSpec.describe SpawnedProcess do
  let(:user) { Factories.user }
  let(:base_attrs) do
    {
      kind: "agent",
      command: "claude --print",
      hostname: "syrus-worker-test",
      started_at: Time.current
    }
  end

  it "creates rows for every known kind" do
    SpawnedProcess::KINDS.each do |kind|
      sp = described_class.create!(base_attrs.merge(kind: kind))
      expect(sp).to be_valid
      expect(sp.running?).to be true
    end
  end

  it "refuses to create rows with unknown kinds" do
    expect {
      described_class.create!(base_attrs.merge(kind: "mcp_sidecar"))
    }.to raise_error(ActiveRecord::RecordInvalid) { |error|
      expect(error.record.errors.where(:kind, :inclusion)).to be_present
    }
  end

  it "rejects unknown outcomes on finalize" do
    sp = described_class.create!(base_attrs)
    expect {
      sp.update!(finished_at: Time.current, outcome: "exploded")
    }.to raise_error(ActiveRecord::RecordInvalid) { |error|
      expect(error.record.errors.where(:outcome, :inclusion)).to be_present
    }
  end

  it "exposes running? / finished? from finished_at" do
    sp = described_class.create!(base_attrs)
    expect(sp).to be_running
    sp.update!(finished_at: Time.current, outcome: "succeeded")
    expect(sp).to be_finished
  end

  it "treats a row with no chunks past the threshold as stale" do
    sp = described_class.create!(base_attrs.merge(started_at: 10.minutes.ago))
    expect(sp).to be_stale
  end

  it "is not stale once finalized" do
    sp = described_class.create!(base_attrs.merge(started_at: 10.minutes.ago, finished_at: Time.current, outcome: "succeeded"))
    expect(sp).not_to be_stale
  end

  it "request_kill! stamps the timestamp and operator id" do
    sp = described_class.create!(base_attrs)
    sp.request_kill!(user: user)
    sp.reload
    expect(sp.kill_requested_at).to be_present
    expect(sp.kill_requested_by_user).to eq(user)
  end

  it "redacts GitHub credentials from command display text" do
    sp = described_class.create!(
      base_attrs.merge(
        command: "git fetch https://x-access-token:ghp_secret@github.com/acme/widgets.git github_pat_11ABC"
      )
    )

    expect(sp.redacted_command).to eq(
      "git fetch https://x-access-token:[REDACTED]@github.com/acme/widgets.git [REDACTED]"
    )
    expect(sp.redacted_command).not_to include("ghp_secret")
    expect(sp.redacted_command).not_to include("github_pat_11ABC")
  end

  it "optionally belongs to a chat session" do
    chat_session = ChatSession.create!(user: user)
    sp = described_class.create!(base_attrs.merge(chat_session: chat_session))

    expect(sp.reload.chat_session).to eq(chat_session)
  end

  it "optionally belongs to an agent" do
    agent = Agent.find_or_create_for!(Factories.run)
    sp = described_class.create!(base_attrs.merge(agent: agent))

    expect(sp.reload.agent).to eq(agent)
  end

  it "defaults agent attribution from the associated run" do
    run = Factories.run
    sp = described_class.create!(base_attrs.merge(run: run))

    expect(sp.reload.agent).to eq(run.agent)
  end

  it "defaults agent attribution from the associated chat session when there is no run" do
    chat_session = ChatSession.create!(user: user)
    sp = described_class.create!(base_attrs.merge(chat_session: chat_session))

    expect(sp.reload.agent).to eq(chat_session.agent)
  end

  it "prefers run agent attribution when both run and chat session are present" do
    run = Factories.run
    chat_session = ChatSession.create!(user: user)
    sp = described_class.create!(base_attrs.merge(run: run, chat_session: chat_session))

    expect(sp.reload.agent).to eq(run.agent)
  end

  describe ".stale" do
    it "scopes to running rows whose heartbeat is older than the threshold" do
      fresh = described_class.create!(base_attrs.merge(last_chunk_at: 1.minute.ago))
      stale = described_class.create!(base_attrs.merge(last_chunk_at: 10.minutes.ago))
      described_class.create!(base_attrs.merge(finished_at: Time.current, outcome: "succeeded"))

      expect(described_class.stale).to contain_exactly(stale)
      expect(described_class.stale).not_to include(fresh)
    end
  end

  describe ".prunable" do
    it "includes finished rows older than the retention window" do
      old = described_class.create!(base_attrs.merge(finished_at: (described_class.retention_window + 1.day).ago, outcome: "succeeded"))
      fresh = described_class.create!(base_attrs.merge(finished_at: 1.hour.ago, outcome: "succeeded"))
      running = described_class.create!(base_attrs)

      expect(described_class.prunable).to contain_exactly(old)
      expect(described_class.prunable).not_to include(fresh, running)
    end

    it "returns none when retention is set to 0 (infinite)" do
      set_retention(:spawned_process, 0)
      old = described_class.create!(base_attrs.merge(finished_at: 10.years.ago, outcome: "succeeded"))

      expect(described_class.prunable).to be_empty
      expect(described_class.exists?(old.id)).to be true
    end
  end
end
