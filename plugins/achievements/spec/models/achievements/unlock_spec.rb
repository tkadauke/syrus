require "rails_helper"
require_relative "../../support/unlock_writes"

RSpec.describe Achievements::Unlock do
  include Achievements::UnlockWrites

  let(:user) { Factories.user }
  let(:other_user) { Factories.user }

  it "records a user unlock once per user and preserves first-unlock evidence" do
    job = Factories.job
    unlock, created = described_class.record!("honor.initium", user_id: user.id, subject: job, evidence: { "pr" => 12 })
    again, created_again = described_class.record!("honor.initium", user_id: user.id, subject: job, evidence: { "pr" => 99 })

    expect(created).to be(true)
    expect(created_again).to be(false)
    expect(again).to eq(unlock)
    expect(again.evidence).to eq({ "pr" => 12 })
    expect(unlock).to have_attributes(subject_type: "job", subject_id: job.id, owner_key: "user:#{user.id}", definition_version: Achievements::Registry.default.fetch("honor.initium").version)
    expect(described_class.record!("honor.initium", user_id: other_user.id, subject: job).last).to be(true)
  end

  it "records instance unlocks once per installation regardless of user" do
    epic = Factories.epic
    unlock, = described_class.record!("honor.sine_macula", user_id: user.id, subject: epic)
    again, created = described_class.record!("honor.sine_macula", user_id: other_user.id, subject: epic)

    expect(created).to be(false)
    expect(again).to eq(unlock)
    expect(unlock).to have_attributes(user_id: nil, owner_key: "instance", scope: "instance")
  end

  it "records a definition that exists only in the supplied registry" do
    custom = Achievements::Definition.build(
      key: "custom.only_here", scope: :user, trigger: "job.landed",
      evaluator: "Achievements::Evaluators::FirstOccurrence", subject_kinds: %i[job],
      category: :landing, rarity: :bronze
    )
    registry = Achievements::Registry.new([ custom ])

    unlock, created = described_class.record!("custom.only_here", user_id: user.id, subject: Factories.job, registry: registry)

    expect(created).to be(true)
    expect(unlock).to be_persisted
    expect(Achievements::Registry.default.find("custom.only_here")).to be_nil
  end

  it "enforces uniqueness in the database" do
    unlock, = described_class.record!("honor.initium", user_id: user.id)
    duplicate = unlock.dup
    expect { duplicate.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "resolves a lost create race to the existing row" do
    # Join both writes to one transaction so the winning insert survives
    # the loser's uniqueness violation in the transactional example.
    described_class.transaction(requires_new: true) do
      winner = nil
      before_next_unlock_insert { winner, = described_class.record!("honor.initium", user_id: user.id) }
      result = described_class.record!("honor.initium", user_id: user.id)

      expect(winner).to be_persisted
      expect(result).to eq([ winner, false ])
    end
  end

  def be_invalid_on(attribute)
    raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors.attribute_names).to include(attribute) }
  end

  it "rejects unknown definitions, missing users, and subject kinds the definition does not allow" do
    expect { described_class.record!("nope") }.to raise_error(KeyError)
    expect { described_class.record!("honor.initium") }.to be_invalid_on(:user_id)
    expect { described_class.record!("honor.initium", user_id: user.id, subject: Factories.epic) }
      .to be_invalid_on(:subject_type)
  end

  describe "evidence" do
    def attempt(evidence) = described_class.record!("honor.initium", user_id: user.id, evidence: evidence)

    it "accepts bounded primitive JSON" do
      expect { attempt({ "a" => [ 1, 2.5, true, nil, "s" ], "b" => { "c" => "d" } }) }.not_to raise_error
    end

    it "rejects symbols keys, objects, deep nesting, long strings, and oversized payloads" do
      expect { attempt({ a: 1 }) }.to be_invalid_on(:evidence)
      expect { attempt({ "a" => Time.current }) }.to be_invalid_on(:evidence)
      expect { attempt({ "a" => { "b" => { "c" => 1 } } }) }.to be_invalid_on(:evidence)
      expect { attempt({ "a" => "x" * 501 }) }.to be_invalid_on(:evidence)
      expect { attempt({ "a" => Array.new(30) { "x" * 400 } }) }.to be_invalid_on(:evidence)
    end
  end

  describe "acknowledgments" do
    it "are per user and idempotent, including for instance unlocks" do
      unlock, = described_class.record!("honor.sine_macula")
      unlock.acknowledge!(user.id)
      unlock.acknowledge!(user.id)
      unlock.acknowledge!(other_user.id)

      expect(unlock.acknowledgments.count).to eq(2)
      expect(unlock.acknowledged_by?(user.id)).to be(true)
      expect(described_class.record!("honor.sine_macula").first.acknowledgments.count).to eq(2)
    end

    it "only lets the attributed user acknowledge a user unlock" do
      unlock, = described_class.record!("honor.initium", user_id: user.id)
      expect { unlock.acknowledge!(other_user.id) }.to raise_error(ArgumentError)
    end

    it "enforces uniqueness in the database" do
      unlock, = described_class.record!("honor.sine_macula")
      acknowledgment = unlock.acknowledge!(user.id)
      expect { acknowledgment.dup.save!(validate: false) }
        .to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
