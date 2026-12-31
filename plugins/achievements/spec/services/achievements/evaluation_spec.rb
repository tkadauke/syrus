require "rails_helper"
require_relative "../../support/unlock_writes"

RSpec.describe Achievements::Evaluation do
  include Achievements::UnlockWrites

  let_it_be(:user) { Factories.user }
  let_it_be(:other_user) { Factories.user }

  def job_closed(user_id: user.id, job_id: 41, kind: "direct", origin: "core", closure_reason: "pr_merged", occurred_at: nil)
    Syrus::DomainEvent.new(
      name: "job.closed", occurred_at: occurred_at,
      payload: { job_id: job_id, user_id: user_id, kind: kind, origin: origin, closure_reason: closure_reason }
    )
  end

  def epic_upserted(state: "done", origin: "operator", user_id: user.id, epic_id: 7)
    Syrus::DomainEvent.new(name: "epic.upserted", payload: { epic_id: epic_id, user_id: user_id, state: state, origin: origin })
  end

  describe "user-scoped definitions" do
    it "credits the creator of an operator's direct job once, however often it is delivered" do
      first = described_class.call(job_closed)
      again = described_class.call(job_closed)

      keys = first.map(&:definition_key)
      expect(keys).to include("honor.nulla_petitio", "honor.initium")
      expect(keys).to eq(keys.uniq)
      expect(keys).to match_array(Achievements::Unlock.pluck(:definition_key))
      expect(again).to be_empty
      unlock = Achievements::Unlock.find_by!(definition_key: "honor.initium")
      expect(unlock).to have_attributes(user_id: user.id, subject_type: "job", subject_id: 41)
      expect(unlock.evidence).to eq({ "event" => "job.closed", "closure_reason" => "pr_merged", "kind" => "direct" })
    end

    it "keeps the first unlock when a later event for a different job arrives out of order" do
      described_class.call(job_closed(job_id: 90, occurred_at: 1.hour.ago))
      described_class.call(job_closed(job_id: 12, occurred_at: 2.hours.ago))

      expect(Achievements::Unlock.where(definition_key: "honor.initium").pluck(:subject_id)).to eq([ 90 ])
    end

    it "awards each user their own unlock" do
      described_class.call(job_closed)
      described_class.call(job_closed(user_id: other_user.id, job_id: 42))

      expect(Achievements::Unlock.where(definition_key: "honor.initium").pluck(:user_id)).to contain_exactly(user.id, other_user.id)
    end

    it "does not credit automated or incidental work" do
      [
        job_closed(kind: "cron"), job_closed(kind: "issue"), job_closed(kind: "agent_insight"),
        job_closed(origin: "scheduled_tasks"), job_closed(user_id: nil), job_closed(user_id: 0)
      ].each { |event| described_class.call(event) }

      expect(Achievements::Unlock.where(definition_key: "honor.initium")).to be_empty
    end

    it "does not award a job that closed without landing" do
      described_class.call(job_closed(closure_reason: "cancelled"))

      expect(Achievements::Unlock.count).to eq(0)
    end
  end

  it "ignores events no adapter understands" do
    expect(described_class.call(Syrus::DomainEvent.new(name: "unknown.event", payload: {}))).to eq([])
    expect(described_class.call(Syrus::DomainEvent.new(name: "job.created", payload: {}))).to eq([])
  end

  it "logs and skips a definition with an unknown evaluator without blocking others" do
    broken = Achievements::Definition.build(
      key: "test.broken", scope: :instance, trigger: "job.closed", evaluator: "Nope::Missing",
      subject_kinds: %i[job], category: :milestone, rarity: :bronze
    )
    registry = Achievements::Registry.new([ broken, *Achievements::Catalog.definitions ])
    allow(Rails.logger).to receive(:error)

    described_class.call(job_closed, registry: registry)
    expect(Achievements::Unlock.exists?(definition_key: broken.key)).to be(false)

    expect(Achievements::Unlock.pluck(:definition_key)).to include("honor.initium", "honor.nulla_petitio")
    expect(Rails.logger).to have_received(:error).with(a_string_including(broken.key, broken.evaluator)).at_least(:once)
  end

  it "converges when two deliveries race to create the same unlock" do
    registry = Achievements::Registry.new([ Achievements::Registry.default.fetch("honor.initium") ])
    winner = nil
    before_next_unlock_insert do
      winner, = Achievements::Unlock.record!("honor.initium", user_id: user.id, subject: Achievements::Subject.new(kind: :job, id: 41))
    end

    Achievements::Unlock.transaction(requires_new: true) do
      expect(described_class.call(job_closed, registry:)).to be_empty
    end
    expect(winner).to be_persisted
    expect(Achievements::Unlock.where(definition_key: "honor.initium").count).to eq(1)
  end

  it "skips a definition whose outcome is invalid without raising" do
    invalid = Achievements::Registry.default.fetch("honor.initium").with(version: nil)
    registry = Achievements::Registry.new([ invalid ])
    allow(Rails.logger).to receive(:error)

    expect(described_class.call(job_closed, registry:)).to be_empty
    expect(Achievements::Unlock.exists?(definition_key: invalid.key)).to be(false)
    expect(Rails.logger).to have_received(:error).with(a_string_including(invalid.key, "ActiveRecord::RecordInvalid")).at_least(:once)
  end

  it "skips an invalid argument while recording an outcome without retrying" do
    definition = Achievements::Registry.default.fetch("honor.initium")
    registry = Achievements::Registry.new([ definition ])
    before_next_unlock_insert { raise ArgumentError }
    allow(Rails.logger).to receive(:error)

    expect(described_class.call(job_closed, registry:)).to be_empty
    expect(Achievements::Unlock.exists?(definition_key: definition.key)).to be(false)
    expect(Rails.logger).to have_received(:error).with(a_string_including(definition.key, "ArgumentError")).at_least(:once)
  end

  it "re-raises a transient persistence failure so delivery is retried, after evaluating the rest" do
    other = Achievements::Definition.build(
      key: "test.other_job", scope: :user, trigger: "job.closed",
      evaluator: Achievements::Registry.default.fetch("honor.initium").evaluator,
      subject_kinds: %i[job], category: :milestone, rarity: :bronze
    )
    registry = Achievements::Registry.new([ other, *Achievements::Catalog.definitions ])
    before_next_unlock_insert { raise ActiveRecord::StatementInvalid, "connection lost" }
    allow(Rails.logger).to receive(:error)

    expect { described_class.call(job_closed, registry: registry) }.to raise_error(ActiveRecord::StatementInvalid)
    expect(Achievements::Unlock.exists?(definition_key: other.key)).to be(false)
    expect(Achievements::Unlock.pluck(:definition_key)).to include("honor.initium", "honor.nulla_petitio")
  end
end
