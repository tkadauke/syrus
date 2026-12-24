require "rails_helper"

RSpec.describe RepairLadder do
  describe "the declared table" do
    it "keys ladders by registered Problem codes" do
      registered = Problem::Kind.entries.map(&:code)

      expect(described_class::TABLE.keys - registered).to be_empty
    end

    it "ends every ladder in break glass and runs automatic rungs before operator rungs" do
      [ *described_class::TABLE.values, described_class::DEFAULT ].each do |ladder|
        expect(ladder.rungs.last).to be_break_glass
        expect(ladder.rungs.count(&:break_glass?)).to eq(1)
        actors = ladder.rungs.map(&:actor)
        expect(actors).to eq(actors.sort_by { |actor| described_class::ACTORS.index(actor) })
      end
    end

    it "never repeats an operation variant within a ladder (no_rung_repeats)" do
      [ *described_class::TABLE.values, described_class::DEFAULT ].each do |ladder|
        expect(ladder.rungs.map(&:identity).uniq.size).to eq(ladder.length)
      end
    end

    it "keeps the retry budgets the per-classification constants carried" do
      expect(described_class.automatic_limit_for("worker_died")).to eq(20)
      described_class::OUTAGE_CODES.each { |code| expect(described_class.automatic_limit_for(code)).to eq(8) }
      expect(described_class.automatic_limit_for("timeout")).to eq(3)
      expect(described_class.automatic_limit_for("never_heard_of_it")).to eq(3)
    end
  end

  describe "validation" do
    let(:retry_rung) { described_class::Rung.automatic(:retry_step) }

    it "rejects a ladder that does not end in break glass" do
      expect { described_class.new("x", [ retry_rung ]) }.to raise_error(described_class::InvalidLadder, /break glass/)
    end

    it "rejects an operation variant that repeats" do
      expect { described_class.new("x", [ retry_rung, retry_rung, described_class::Rung.break_glass ]) }
        .to raise_error(described_class::InvalidLadder, /repeats/)
    end

    it "rejects an automatic rung after an operator rung" do
      rungs = [ described_class::Rung.operator(:new_attempt), retry_rung, described_class::Rung.break_glass ]

      expect { described_class.new("x", rungs) }.to raise_error(described_class::InvalidLadder, /precede/)
    end

    it "rejects an operation outside the actor's vocabulary" do
      rung = described_class::Rung.automatic(:new_attempt)

      expect { described_class.new("x", [ rung, described_class::Rung.break_glass ]) }
        .to raise_error(described_class::InvalidLadder, /not a reconciler operation/)
    end
  end

  describe "actor and consent" do
    it "runs a reconciler rung without consent and an operator rung only with it" do
      expect(described_class::Rung.automatic(:retry_step).reconciler_may_run?).to be(true)
      expect(described_class::Rung.operator(:new_attempt).reconciler_may_run?).to be(false)
      expect(described_class::Rung.operator(:new_attempt).reconciler_may_run?(consented: true)).to be(true)
    end
  end

  describe "#automatic_limit and #held?" do
    it "counts the rungs before the first operator rung" do
      ladder = described_class.for("worker_died")

      expect(ladder.automatic_limit).to eq(20)
      expect(ladder.rung_at(20).actor).to eq(:operator)
      expect(ladder.held?(ladder.length - 1)).to be(false)
      expect(ladder.held?(ladder.length)).to be(true)
    end
  end

  describe ".clamp_wait" do
    it "bounds a wait at the cap" do
      expect(described_class.clamp_wait(10.years)).to eq(described_class::WAIT_CAP.to_f)
      expect(described_class.clamp_wait(30)).to eq(30.0)
    end
  end

  describe ".merge_train_rung_name" do
    def rung(overrides = {})
      described_class.merge_train_rung_name(
        **{ config_determined: true, ladder: %w[keep_assembly keep_fixes], instance_default: "restart",
            attempt_number: 1, retry_budget_limit: 3 }.merge(overrides)
      )
    end

    it "restarts when the configuration could not be read" do
      expect(rung(config_determined: false)).to eq("restart")
    end

    it "walks the ladder by attempt and restarts past the budget" do
      expect(rung(attempt_number: 1)).to eq("keep_assembly")
      expect(rung(attempt_number: 2)).to eq("keep_fixes")
      expect(rung(attempt_number: 3)).to eq("restart")
      expect(rung(attempt_number: 4)).to eq("restart")
      expect(rung(attempt_number: 0)).to eq("restart")
    end

    it "applies the budget to the instance default too" do
      expect(rung(ladder: nil, instance_default: "keep_assembly", attempt_number: 3)).to eq("keep_assembly")
      expect(rung(ladder: nil, instance_default: "keep_assembly", attempt_number: 4)).to eq("restart")
    end

    it "skips rungs that are not implemented and accepts lazy facts" do
      expect(rung(ladder: -> { %w[teleport keep_fixes] })).to eq("keep_fixes")
      expect(rung(ladder: %w[teleport])).to eq("restart")
    end
  end
end
