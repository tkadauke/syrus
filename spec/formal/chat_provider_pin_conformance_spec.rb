require "rails_helper"

RSpec.describe "Chat provider pin model conformance" do
  cases = FormalConformance.cases("chat_provider_pin")

  Resolution = Data.define(:matched_rule, :held, :panel) do
    def held? = held
    def panel? = panel
  end
  Candidate = Data.define(:account_id)
  Decision = Data.define(:candidate, :selected_provider, :exhausted, :held) do
    def exhausted? = exhausted
    def held? = held
    def artifact = {}
  end

  cases.each do |example|
    description = example.slice("explicit_provider", "matching_rule", "hold", "panel", "candidate",
                                "candidate_available", "account_allowed", "routing_error")

    it "matches the model for #{description.inspect}" do
      user = Factories.user(chat_provider: example.fetch("default_provider"))
      role = example.fetch("valid_context") ? AgentRole::CHAT_PLANNER : "not:a-chat-role"
      resolution = Resolution.new(
        matched_rule: example.fetch("matching_rule") ? Object.new : nil,
        held: example.fetch("hold"),
        panel: example.fetch("panel")
      )
      decision = Decision.new(
        candidate: Candidate.new(account_id: example.fetch("account_allowed") ? "usable-account" : nil),
        selected_provider: example.fetch("candidate"),
        exhausted: !example.fetch("candidate_available") || !example.fetch("account_allowed"),
        held: false
      )

      if example.fetch("routing_error")
        allow(ProviderRouting::Resolver).to receive(:resolve).and_raise("routing failed")
      else
        allow(ProviderRouting::Resolver).to receive(:resolve).and_return(resolution)
        allow(ProviderRouting::AvailabilitySelector).to receive(:call).and_return(decision)
      end

      selection = ProviderRouting::ChatSelector.call(
        user: user,
        role: role,
        explicit_provider: example["explicit_provider"]
      )

      expect(selection.provider).to eq(example.fetch("provider"))
      expect(selection.source).to eq(example.fetch("source"))
    end
  end
end
