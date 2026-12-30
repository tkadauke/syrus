require "rails_helper"

RSpec.describe Prompts::AgentQuestionPolicy do
  QuestionEagerness::Base::LEVELS.each do |level|
    it "renders #{level} with guidance for each standalone decision" do
      resolution = AgentQuestions::PolicyResolution::Result.new(
        eagerness: level, eagerness_source: "job", timeout: nil, timeout_source: "default"
      )

      prompt = described_class.new(resolution: resolution).to_s
      expect(prompt).to include("Effective eagerness: #{level}", "Answer timeout: off")
      expect(prompt.squish).to include(
        "including later items in a batch", "without the sidebar header, Job, transcript or earlier answers",
        "application or system and the feature", "what someone is doing", "what happens today",
        "why the answer matters", "everyday language", "one concrete decision",
        "visible question", "recommend and why", "match the separate default",
        "what people will experience", "meaningful tradeoffs"
      )
    end
  end

  it "shows how to rewrite both reminder questions with their own context and outcomes" do
    resolution = AgentQuestions::PolicyResolution::Result.new(
      eagerness: "balanced", eagerness_source: "job", timeout: nil, timeout_source: "default"
    )
    prompt = described_class.new(resolution: resolution).to_s

    examples = prompt.split("Before — ")
    context = "After — In Sound Finder’s Watch feature"
    expect(examples).to include(
      a_string_starting_with("The window editor").and(including(context, "Which listening periods",
        "unexpected alerts", "opt in for each period", "all unpaused periods")),
      a_string_starting_with("How should setup").and(including(context, "saved sound search", "a “hunt”",
        "fix the schedule", "wrong sound", "current pitch"))
    )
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
