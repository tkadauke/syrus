require "rails_helper"

RSpec.describe Prompts::SkillLoader do
  describe ".render" do
    let(:skill_content) do
      <<~MD
        ---
        name: test
        description: A test skill
        ---

        Hello $ARGUMENTS world
      MD
    end

    around do |example|
      Dir.mktmpdir do |dir|
        @path = File.join(dir, "skill.md")
        File.write(@path, skill_content)
        example.run
      end
    end

    it "strips YAML frontmatter and substitutes $ARGUMENTS" do
      result = described_class.render(@path, "beautiful")
      expect(result).to eq("Hello beautiful world")
    end

    it "preserves replacement-like sequences in arguments literally" do
      arguments = "regex \\\\d+; literal $ARGUMENTS; match \\&; whole \\0; before \\`; after \\'"

      result = described_class.render(@path, arguments)

      expect(result).to eq("Hello #{arguments} world")
    end

    it "strips leading and trailing whitespace from the rendered body" do
      File.write(@path, "---\nname: t\n---\n\n  $ARGUMENTS  ")
      expect(described_class.render(@path, "x")).to eq("x")
    end

    it "leaves content intact when there is no frontmatter" do
      File.write(@path, "Do $ARGUMENTS things")
      expect(described_class.render(@path, "cool")).to eq("Do cool things")
    end

    it "propagates Errno::ENOENT when the skill file does not exist" do
      File.delete(@path)
      expect {
        described_class.render(@path, "args")
      }.to raise_error(Errno::ENOENT)
    end
  end
end
