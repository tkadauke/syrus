require "rails_helper"

RSpec.describe CodexErrorClassifier do
  it "maps a context-window error code to the prompt-too-long outcome" do
    raw = %({"type":"error","status":400,"error":{"type":"invalid_request_error","code":"context_length_exceeded","message":"x"}})

    expect(described_class.outcome_for(raw)).to eq(Syrus::Host::ProviderPromptTooLong::OUTCOME)
  end

  it "maps a 5xx upstream status to server_error" do
    expect(described_class.outcome_for(%({"type":"error","status":503,"error":{"message":"x"}}))).to eq("server_error")
  end

  it "does not read context wording in an unstructured message" do
    expect(described_class.outcome_for("Codex ran out of room in the model's context window; maximum context length")).to be_nil
  end
end
