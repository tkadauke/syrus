require "rails_helper"

RSpec.describe Prompts::ImplementationContract do
  it "keeps the operator-invocable implement skill pinned to the canonical file" do
    skill = File.read(Rails.root.join(".claude/skills/implement/SKILL.md"))

    expect(skill).to include("config/agent_prompts/implementation_contract.md")
    expect(skill).not_to include("Git pipeline contract — Syrus runs your work through")
  end

  it "preserves task context before the provider-neutral contract" do
    prompt = described_class.new(task_context: "Origin-specific task context").to_s

    expect(prompt).to start_with("Origin-specific task context")
    expect(prompt).to include(Prompts::GitSafety::TEXT)
    expect(prompt).to include(Prompts::ShellCommandExecutionContract::TEXT)
    expect(prompt).to include("# Syrus implementation contract")
  end

  it "reserves report_cannot_proceed for blockers an operator cannot answer" do
    prompt = described_class.new(task_context: "Do the work.").to_s

    expect(prompt).to include(
      "Use `report_cannot_proceed` only for",
      "environment/capability blocker that an operator answer cannot resolve",
      "do not use it for a product or implementation decision"
    )
  end
end
