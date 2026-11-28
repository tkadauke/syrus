require "rails_helper"

RSpec.describe Job::ClosureReason do
  it "owns category, success, reference, note, and agent-confirmation metadata" do
    expect(described_class.fetch("pr_merged")).to have_attributes(category: "delivered", success: true)
    expect(described_class.fetch("superseded")).to have_attributes(category: "replaced", requires_reference: true)
    expect(described_class.fetch("infeasible")).to have_attributes(category: "declined", requires_note: true,
                                                                    agent_without_confirmation: false)
    expect(described_class.successful_values).to include("not_needed", "already_implemented")
    expect(described_class.values).not_to include("pr_approved", "no_changes", "replaced")
  end

  it "normalizes persisted legacy synonyms at the closure boundary" do
    expect(described_class.normalize("no_changes")).to eq("not_needed")
    expect(described_class.normalize("replaced")).to eq("superseded")
  end
end
