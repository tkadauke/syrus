require "rails_helper"

RSpec.describe CodexErrorClassifier do
  it "maps a structured context-window code to provider_prompt_too_long" do
    raw = { error: { code: "context_length_exceeded", message: "x" } }.to_json

    expect(described_class.outcome_for(raw)).to eq("provider_prompt_too_long")
  end

  it "does not read context wording in the message as a prompt-too-long signal" do
    expect(described_class.outcome_for("Codex ran out of room in the model's context window. context length too long")).to be_nil
  end
end
