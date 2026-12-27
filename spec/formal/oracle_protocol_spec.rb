require "rails_helper"
require "open3"
require Rails.root.join("lib/syrus/formal_mirrors")

# The shared oracle command line (formal/ORACLE.md, Part 2) as the core
# `syrus_oracle` serves it. Every package's oracle runs the same
# SyrusModel.Oracle.run, so these hold the contract Ruby callers rely on:
# exit codes, the `output`/`error` envelope, and refusing a fixture for a
# simulator model.
#
# Runs only where the oracle has been built (`cd formal && lake build
# syrus_oracle`), so the regular suite does not need Lean.
RSpec.describe "Lean oracle protocol", :lean_oracle, if: LeanOracle.available? do
  def oracle(*args, stdin: "")
    out, status = Open3.capture2(LeanOracle::BINARY.to_s, *args, stdin_data: stdin)
    [ JSON.parse(out), status.exitstatus ]
  end

  let(:lost_cleanup) { Rails.root.join("formal/contracts/work_engine_traces/lost_cleanup.json").read }

  it "lists the kernel as a simulator model" do
    listing, code = oracle("list")

    expect(code).to eq(0)
    expect(listing.fetch("models")).to include({ "name" => "kernel.reconcile", "mode" => "simulator" })
  end

  it "answers one world inside an output envelope" do
    answer, code = oracle("answer", "kernel.reconcile", stdin: lost_cleanup)

    expect(code).to eq(0)
    report = answer.fetch("output")
    expect(report).to include("schema_version" => 1, "valid" => true, "next_state_issues" => [])
    expect(report.fetch("issues")).not_to be_empty
  end

  it "gives the Ruby caller the same report" do
    expect(LeanOracle.call(JSON.parse(lost_cleanup))).to eq(oracle("answer", "kernel.reconcile", stdin: lost_cleanup).first.fetch("output"))
  end

  it "exits 2 with an error when the model rejects its input" do
    error, code = oracle("answer", "kernel.reconcile", stdin: JSON.generate(units: 3))

    expect(code).to eq(2)
    expect(error.fetch("error")).to be_a(String)
  end

  it "exits 1 for an unknown model, naming the known ones" do
    error, code = oracle("answer", "no.such.model")

    expect(code).to eq(1)
    expect(error.fetch("error")).to include("kernel.reconcile")
  end

  it "has no fixture for a simulator model" do
    error, code = oracle("fixture", "kernel.reconcile")

    expect(code).to eq(1)
    expect(error.fetch("error")).to include("simulator")
  end

  it "exits 1 with usage on an unknown command" do
    error, code = oracle("frobnicate")

    expect(code).to eq(1)
    expect(error.fetch("error")).to start_with("usage:")
  end

  it "answers many inputs at once, in order" do
    inputs = [ { core: true, claims_effect: true, registered_card: true, own_card: true },
               { core: false, claims_effect: false, registered_card: true, own_card: true } ]
    answer, code = oracle("answers", "approval_effect", stdin: JSON.generate(inputs))

    expect(code).to eq(0)
    expect(answer.fetch("outputs")).to eq(inputs.map { |input| LeanOracle.answer("approval_effect", input) })
    expect(LeanOracle.answers("approval_effect", inputs)).to eq(answer.fetch("outputs"))
  end

  it "names the rejected input when answering many" do
    error, code = oracle("answers", "approval_effect", stdin: JSON.generate([ { core: true } ]))

    expect(code).to eq(2)
    expect(error.fetch("error")).to start_with("input 0:")
  end

  # formal/ORACLE.md, Part 1: the architecture suite holds each declaration
  # to its committed files; this is the other direction, which needs the
  # binary. The kernel is checked by
  # spec/services/work_engine/lean_oracle_conformance_spec.rb and mirrors no
  # single model file.
  it "has a conformance block for every model it lists" do
    listing, = oracle("list")
    claimed = Syrus::FormalMirrors.models(Rails.root).select { |entry| entry.manifest.base.empty? }
      .to_h { |entry| [ entry.conformance.oracle, entry ] }
    unclaimed = listing.fetch("models").reject do |model|
      name = model.fetch("name")
      next true if name == LeanOracle::KERNEL_MODEL

      entry = claimed[name]
      next false unless entry
      next true if entry.conformance.mode == model.fetch("mode")

      # An interleaving check can cover the full protocol while the oracle
      # exposes a pure decision subset as a committed fixture. Keep requiring
      # that fixture so a mislabeled oracle model cannot pass by implication.
      entry.conformance.mode == "interleaving" && model.fetch("mode") == "fixture" &&
        Rails.root.join("formal/fixtures/#{name}.json").file?
    end

    expect(unclaimed).to be_empty
  end
end
