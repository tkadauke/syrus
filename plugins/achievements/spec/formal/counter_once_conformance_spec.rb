require "rails_helper"

RSpec.describe "CounterOnce model conformance" do
  FormalConformance.cases("counter_once").each do |example|
    it "matches #{example.fetch('actions').map { |action| action.fetch('kind') }.join(' then ')}" do
      threshold = example.fetch("threshold")
      example.fetch("actions").each do |action|
        events = action.fetch("events")
        if action.fetch("kind") == "observe"
          Achievements::Progress.observe!(key: "formal_counter", owner_key: "instance",
            event_key: events.fetch(0), threshold:)
        else
          Achievements::Progress.seed!(key: "formal_counter", owner_key: "instance",
            event_keys: events, threshold:)
        end
      end

      progress = Achievements::Progress.find_by!(key: "formal_counter", owner_key: "instance")
      observations = Achievements::Observation.where(key: "formal_counter", owner_key: "instance")
        .pluck(:event_key).map(&:to_i).sort
      expect(value: progress.value, observations:).to eq(
        value: example.fetch("value"), observations: example.fetch("observations")
      )
    end
  end
end
