require "rails_helper"
require Rails.root.join("lib/syrus/formal_coverage")

# The invariant monitor runs the proved-unreachable alarm (formal/INTEGRATION.md,
# layer 4) on its schedule, so a state the Lean models prove impossible opens
# an episode as soon as the reconciler sees it.
RSpec.describe Invariants::ProvedUnreachable do
  let(:now) { Time.zone.parse("2026-12-17 12:00:00") }
  let(:coverage) do
    items = Syrus::FormalCoverage.load(Rails.root.join("formal/coverage")).fetch("items")
    items.find { |item| item["expected"] == "never" && Array(item["issue_kinds"]).any? }
  end
  let(:kind) { coverage.fetch("issue_kinds").first }

  def event(at:, job_id: nil)
    WorkEngineReconcilerActivityEvent.create!(event_type: "issues_detected", source: "spec", issue_kind: kind,
      job_id:, message: "detected #{kind}", details: {}, occurred_at: at)
  end

  it "is registered with the monitor" do
    expect(Invariants.keys).to include("proved_unreachable")
  end

  it "declares its rolling sighting window, unlike the state-checking invariants" do
    expect(described_class.sighting_window).to eq(24.hours)
    expect(Invariants::Base.sighting_window).to be_nil
    expect(Invariants::ZombieWorkflows.sighting_window).to be_nil
    expect(Invariants::WaitCycles.sighting_window).to be_nil
    Invariants.registry.each do |invariant|
      next unless invariant.sighting_window

      expect(invariant.sighting_window).to be_positive, "#{invariant.key} must declare a positive sighting window"
    end
  end

  it "reports a proved-unreachable kind seen inside the window as a critical violation" do
    event(at: now - 2.hours)
    event(at: now - 1.hour)

    violations = described_class.call(now:)

    expect(violations.size).to eq(1)
    expect(violations.first).to have_attributes(severity: "critical", subject_type: "FormalCoverageItem",
      subject_id: coverage.fetch("id"), discriminator: kind)
    expect(violations.first.details).to include("count" => 2, "issue_kind" => kind)
    expect(violations.first.message).to include(kind)
  end

  it "ignores sightings outside the window and after now" do
    event(at: now - 3.days)
    event(at: now + 1.hour)

    expect(described_class.call(now:)).to be_empty
    expect(described_class.call(now:, window: 4.days).size).to eq(1)
  end

  it "looks only at the scope's Jobs" do
    event(at: now - 1.hour, job_id: 41)

    expect(described_class.call(now:, scope: Invariants::Scope.for_jobs([ 42 ]))).to be_empty
    expect(described_class.call(now:, scope: Invariants::Scope.for_jobs([ 41 ])).size).to eq(1)
  end
end
