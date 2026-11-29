require "rails_helper"

RSpec.describe Prompts::DirectJob do
  describe "#to_s" do
    it "includes the operator's prompt text" do
      out = described_class.new(prompt: "Fix the flaky login spec.").to_s
      expect(out).to include("Fix the flaky login spec.")
    end

    it "strips leading and trailing whitespace from the prompt" do
      out = described_class.new(prompt: "   some prompt   ").to_s
      expect(out).to start_with("some prompt")
    end

    it "includes the canonical implementation contract" do
      out = described_class.new(prompt: "Do something.").to_s
      expect(out).to include(Prompts::GitSafety::TEXT)
      expect(out).to include("# Syrus implementation contract")
      expect(out).to include("DO NOT call `submit_summary`")
    end

    it "places the prompt before the git safety block" do
      out = described_class.new(prompt: "My task.").to_s
      prompt_pos = out.index("My task.")
      safety_pos = out.index(Prompts::GitSafety::TEXT)
      expect(prompt_pos).to be < safety_pos
    end

    it "includes Epic context between the operator prompt and git safety when present" do
      epic = instance_double(
        Epic,
        slug: "EPIC-70",
        title: "Syrus CLI and test planning",
        description: "The Epic covers a Go CLI and a Rails test planning step."
      )

      out = described_class.new(prompt: "Implement the Go checkout command.", epic: epic).to_s

      prompt_pos = out.index("Implement the Go checkout command.")
      epic_pos = out.index("EPIC-70: Syrus CLI and test planning")
      guard_pos = out.index("Do not implement the entire Epic")
      safety_pos = out.index(Prompts::GitSafety::TEXT)

      expect(prompt_pos).to be < epic_pos
      expect(epic_pos).to be < safety_pos
      expect(guard_pos).to be < safety_pos
    end

    it "includes memory context before the git safety block when the store has some" do
      user = Factories.user
      repository = Factories.repository(user: user)
      # What the store renders is the store's business; the composition order
      # is core's.
      allow(Syrus::Memory).to receive(:prompt_context)
        .with(user: user, repository_ids: [ repository.id ])
        .and_return("# Memory: feedback (7)\nAlways include regression coverage.")

      out = described_class.new(
        prompt: "Implement the requested change.",
        user: user,
        repository_ids: [ repository.id ]
      ).to_s

      expect(out).to include("Always include regression coverage.")
      expect(out.index("# Memory: feedback (7)")).to be < out.index(Prompts::GitSafety::TEXT)
    end

    context "when the prompt is a skill invocation" do
      it "passes the skill slash-command through unchanged" do
        out = described_class.new(prompt: "/configure-syrus-prep").to_s
        expect(out).to start_with("/configure-syrus-prep")
      end

      it "still appends the canonical contract without changing the invocation" do
        out = described_class.new(prompt: "/configure-syrus-prep").to_s
        expect(out).to include(Prompts::GitSafety::TEXT)
        expect(out).to include("# Syrus implementation contract")
      end
    end
  end
end
