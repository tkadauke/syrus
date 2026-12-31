require "rails_helper"

RSpec.describe Job::ClosureReason do
  it "owns category, success, reference, note, and agent-confirmation metadata" do
    expect(described_class.fetch("pr_merged")).to have_attributes(category: "delivered", success: true)
    expect(described_class.fetch("superseded")).to have_attributes(category: "replaced", requires_reference: true)
    expect(described_class.fetch("infeasible")).to have_attributes(category: "declined", requires_note: true,
                                                                    agent_without_confirmation: false)
    expect(described_class.successful_values).to include("not_needed", "already_implemented")
    expect(described_class.external_pr_tracker_values).to include("external_pr_superseded")
    trackers = described_class.entries.select(&:tracks_external_pr_terminal_state)
    expect(described_class.external_pr_tracker_values).to match_array(trackers.map(&:reason))
    expect(described_class.values).not_to include("pr_approved", "no_changes", "replaced")
    # PollPullRequestJob closes a Job whose PR carries the syrus-stop label.
    expect(described_class.fetch("syrus_stop")).to have_attributes(category: "external", success: false)
  end

  it "normalizes persisted legacy synonyms at the closure boundary" do
    expect(described_class.normalize("no_changes")).to eq("not_needed")
    expect(described_class.normalize("replaced")).to eq("superseded")
  end
end

RSpec.describe Job::ClosureActor do
  it "normalizes human, agent, and coworker provenance vocabulary" do
    coworker = Struct.new(:kind).new("coworker")

    expect(described_class.type_for(nil)).to eq("human")
    expect(described_class.type_for(nil, requested_by: "agent")).to eq("agent")
    expect(described_class.type_for(coworker, requested_by: "agent")).to eq("coworker")
  end
end

RSpec.describe Job::ClosureReason, ".abandoning?" do
  it "marks the categories that walk away from a Job's work, including legacy names" do
    expect(described_class.abandoning?("cancelled")).to be(true)
    expect(described_class.abandoning?("operator_cancelled")).to be(true)
    expect(described_class.abandoning?("duplicate")).to be(true)
    expect(described_class.abandoning?("infeasible")).to be(true)
    expect(described_class.abandoning?("repair_exhausted")).to be(true)
    expect(described_class.abandoning?("pr_merged")).to be(false)
    expect(described_class.abandoning?("pr_closed")).to be(false)
    expect(described_class.abandoning?("local_mode_cancelled")).to be(false)
    expect(described_class.abandoning?(nil)).to be(false)
  end
end
