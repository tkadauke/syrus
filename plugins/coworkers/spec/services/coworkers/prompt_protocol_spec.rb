require "rails_helper"

RSpec.describe Coworkers::PromptProtocol do
  it "places precedence before task input and the checklist at the end" do
    prompt = described_class.wrap("CONTRADICTORY SCHEDULE INPUT")

    expect(prompt.index("Owner-first instruction precedence")).to be < prompt.index("CONTRADICTORY SCHEDULE INPUT")
    expect(prompt).to end_with(described_class::CHECKLIST)
    expect(prompt).to include("owner's latest message", "## Owner rules", "task inputs only")
  end

  it "keeps the generated correction language free of obsolete immutable-memory wording" do
    generated = [ Coworkers::Create::AGENTS, described_class.wrap("journal") ].join("\n")

    expect(generated.downcase).not_to include("never delete", "never rewrite")
  end
end
