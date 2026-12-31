require "rails_helper"

class ProviderSessionSpecOwner < ApplicationRecord
  self.table_name = "jobs"

  has_one :provider_session, as: :resumable
end

RSpec.describe ProviderSession do
  let_it_be(:run) { Factories.job_with_run.initial_run }

  describe "validations + association" do
    it "requires a session_id" do
      s = described_class.new(resumable: run, session_id: "")
      expect(s).not_to be_valid
      expect(s.errors[:session_id]).to be_present
    end

    it "requires a resumable" do
      s = described_class.new(session_id: "uuid")
      expect(s).not_to be_valid
    end

    it "validates provider" do
      s = described_class.new(resumable: run, session_id: "uuid", provider: "oracle")
      expect(s).not_to be_valid
      expect(s.errors[:provider]).to be_present
    end

    it "destroys with the parent Run" do
      s = described_class.create!(resumable: run, session_id: "uuid", transcript_jsonl: "x")
      expect { run.destroy }.to change { described_class.where(id: s.id).count }.by(-1)
    end

    it "keeps Run#provider_session working through the polymorphic association" do
      session = run.create_provider_session!(session_id: "uuid", transcript_jsonl: "x")

      expect(run.reload.provider_session).to eq(session)
      expect(session.resumable).to eq(run)
      expect(session.run_id).to eq(run.id)
    end

    it "allows another model to own a ProviderSession through the same polymorphic interface" do
      owner = ProviderSessionSpecOwner.find(Factories.job_with_run.id)
      session = owner.create_provider_session!(session_id: "uuid", transcript_jsonl: "x")

      expect(owner.reload.provider_session).to eq(session)
      expect(session.resumable).to eq(owner)
      expect(session.run_id).to be_nil
    end
  end

  describe ".with_succeeded_transcript" do
    it "includes succeeded Runs that still have a non-nil transcript_jsonl" do
      succeeded_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.succeed!; r.save! }
      session = described_class.create!(resumable: succeeded_run, session_id: "s", transcript_jsonl: "data")
      expect(described_class.with_succeeded_transcript).to include(session)
      expect(session).not_to be_transcript_pruned
    end

    it "excludes succeeded Runs whose transcript_jsonl is already nil" do
      succeeded_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.succeed!; r.save! }
      session = described_class.create!(resumable: succeeded_run, session_id: "s", transcript_jsonl: nil)
      expect(described_class.with_succeeded_transcript).not_to include(session)
      expect(session).to be_transcript_pruned
    end

    it "excludes failed and cancelled Runs regardless of transcript content" do
      failed_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }
      session = described_class.create!(resumable: failed_run, session_id: "f", transcript_jsonl: "data")
      expect(described_class.with_succeeded_transcript).not_to include(session)
    end
  end

  describe "session lookup" do
    it "is served by the session_id index" do
      described_class.create!(resumable: run, session_id: "session-lookup", transcript_jsonl: "x")

      plan = ActiveRecord::Base.connection
                               .select_all("EXPLAIN QUERY PLAN #{described_class.where(session_id: "session-lookup").limit(1).to_sql}")
                               .map { |row| row["detail"] }

      provider_session_step = plan.find { |detail| detail.include?("provider_sessions") }

      expect(provider_session_step).to include("index_provider_sessions_on_session_id")
      expect(provider_session_step).not_to include("SCAN")
    end
  end

  describe ".prunable" do
    it "includes sessions whose Run is terminal AND older than the configured retention window" do
      old_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }
      new_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }

      old_session = described_class.create!(resumable: old_run, session_id: "old", transcript_jsonl: "x")
      new_session = described_class.create!(resumable: new_run, session_id: "new", transcript_jsonl: "x")
      old_session.update_columns(updated_at: (described_class.retention_window + 1.day).ago)

      expect(described_class.prunable.pluck(:id)).to eq([ old_session.id ])
      expect(described_class.prunable).not_to include(new_session)
    end

    it "keeps a terminal session exactly at the retention boundary" do
      travel_to(Time.zone.parse("2026-10-26 12:00:00")) do
        terminal_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }
        session = described_class.create!(resumable: terminal_run, session_id: "boundary", transcript_jsonl: "large payload")
        session.update_columns(updated_at: described_class.retention_window.ago)

        expect(described_class.prunable).not_to include(session)
      end
    end

    it "returns none when retention is set to 0 (infinite)" do
      set_retention(:provider_session, 0)
      old_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }
      old_session = described_class.create!(resumable: old_run, session_id: "old", transcript_jsonl: "x")
      old_session.update_columns(updated_at: 10.years.ago)

      expect(described_class.prunable).to be_empty
    end

    # Rows here are few but enormous (~375KB of transcript each), so an
    # unindexed prune has to pull the whole tablespace through the buffer pool
    # just to decide what expired — one production DELETE ran 1,952 seconds
    # holding row locks. The scope must stay index-served on both filter
    # columns. Plan syntax below is SQLite's (the test database); MySQL picks
    # the same index for the same reason.
    it "is served by the resumable_type/updated_at index rather than a scan" do
      plan = ActiveRecord::Base.connection
                               .select_all("EXPLAIN QUERY PLAN #{described_class.prunable.to_sql}")
                               .map { |row| row["detail"] }

      provider_session_step = plan.find { |detail| detail.include?("provider_sessions") }

      expect(provider_session_step).to include("index_provider_sessions_on_resumable_type_updated_at")
      expect(provider_session_step).not_to include("SCAN")
    end

    it "excludes sessions whose Run is still active even if old" do
      active_run = Factories.job_with_run.initial_run  # state=queued
      session = described_class.create!(resumable: active_run, session_id: "active", transcript_jsonl: "x")
      session.update_columns(updated_at: 1.year.ago)

      expect(described_class.prunable).not_to include(session)
    end
  end

  describe ".payload_prunable" do
    it "includes terminal Run payloads strictly older than one week" do
      travel_to(Time.zone.parse("2026-10-26 12:00:00")) do
        stale_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.succeed!; r.save! }
        boundary_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }
        active_run = Factories.job_with_run.initial_run
        stale = described_class.create!(resumable: stale_run, session_id: "stale", transcript_jsonl: "large")
        boundary = described_class.create!(resumable: boundary_run, session_id: "boundary", transcript_jsonl: "large")
        active = described_class.create!(resumable: active_run, session_id: "active", transcript_jsonl: "large")
        stale.update_columns(updated_at: described_class::PAYLOAD_RETENTION.ago - 1.second)
        boundary.update_columns(updated_at: described_class::PAYLOAD_RETENTION.ago)
        active.update_columns(updated_at: 1.year.ago)

        expect(described_class.payload_prunable).to contain_exactly(stale)
        expect(described_class.payload_prunable).not_to include(boundary, active)
      end
    end

    it "excludes metadata-only sessions" do
      terminal_run = Factories.job_with_run.initial_run.tap { |r| r.start!; r.fail!; r.save! }
      session = described_class.create!(resumable: terminal_run, session_id: "metadata", transcript_jsonl: nil)
      session.update_columns(updated_at: 1.year.ago)

      expect(described_class.payload_prunable).not_to include(session)
    end
  end
end
