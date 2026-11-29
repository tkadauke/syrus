require "rails_helper"

RSpec.describe Prompts::AgentQuestionPolicy do
  it "renders every resolved eagerness without silently falling back" do
    QuestionEagerness::Base::LEVELS.each do |level|
      resolution = AgentQuestions::PolicyResolution::Result.new(
        eagerness: level, eagerness_source: "job", timeout: nil, timeout_source: "default"
      )

      expect(described_class.new(resolution: resolution).to_s).to include("Effective eagerness: #{level}")
    end
  end

  it "makes a question-friendly policy actionable for a material ambiguity" do
    resolution = AgentQuestions::PolicyResolution::Result.new(
      eagerness: "collaborative", eagerness_source: "job",
      timeout: 2.hours, timeout_source: "repository"
    )

    prompt = described_class.new(resolution: resolution).to_s

    expect(prompt).to include("`ask_user_question` inbox is an intentional workflow mechanism")
    expect(prompt).to include("parks this step")
    expect(prompt).to include("resumes this same provider session")
    expect(prompt).to include("Batch every foreseeable question")
    expect(prompt).to include("one defensible default")
    expect(prompt).to include("end the turn immediately")
    expect(prompt).to include("Effective eagerness: collaborative")
    expect(prompt).to include("Effective eagerness source: job")
    expect(prompt).to include("Answer timeout: 2 hours (source: repository)")
    expect(prompt).to include("one-shot or unattended does not forbid asking")
    expect(prompt).to include("`report_cannot_proceed` only for a capability or environment blocker")
  end
end
