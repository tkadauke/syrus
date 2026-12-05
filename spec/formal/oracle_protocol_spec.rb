require "rails_helper"
require "open3"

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
end
