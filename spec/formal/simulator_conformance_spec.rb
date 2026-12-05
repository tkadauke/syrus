require "rails_helper"

# Conformance (formal/ORACLE.md) for the `simulator` models: every work-engine
# simulation scenario is replayed once with every recorder in
# spec/support/formal_simulators.rb installed. Each recorder exports the
# records a decision reads into its model's input wherever the engine takes
# that decision, and notes what the Ruby decided. The oracle then answers
# each model's inputs in one `answers` call, and every answer must be the
# Ruby's decision.
RSpec.describe "Simulator model conformance", :work_engine_simulation_assertions, :lean_oracle,
  if: LeanOracle.available? do
  LeanOracle.simulation_scenarios.each do |scenario, path|
    it "agrees with every simulator model throughout #{scenario}" do
      recorders = FormalSimulators::RECORDERS.map { |recorder| recorder.new(self) }
      recorders.each(&:install)

      WorkEngine::Simulation::ScenarioRunner.call(
        path:, max_ticks: 50, invariants: false, tick_observer: ->(tick) { recorders.each { |r| r.tick(tick) } }
      )

      mismatches = recorders.flat_map do |recorder|
        answers = LeanOracle.answers(recorder.model, recorder.observations.map(&:input))
        recorder.observations.zip(answers).filter_map { |observation, answer| recorder.mismatch(observation, answer) }
          .map { |message| "#{recorder.model}: #{message}" }
      end
      FormalSimulators.coverage&.call(scenario, recorders)

      expect(mismatches).to be_empty, mismatches.first(10).join("\n")
    end
  end
end
