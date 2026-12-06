require "rails_helper"
require "tmpdir"

# Conformance (formal/ORACLE.md) for the `simulator` models under the
# work-engine fuzzer. The scripted replay (simulator_conformance_spec.rb)
# only reaches the states somebody wrote a scenario for; a stranded reopened
# Step or a failing branch Step asking for its try node shows up only when
# the order of events changes. Each example here is one deterministic fuzz
# iteration: the fuzzer picks a seed scenario, runs it unperturbed as its
# baseline, then again with injected perturbations (a worker dying, main
# moving, an operator pause, ...), skipping the clock forward once when the
# world goes quiet. Every recorder watches both runs, and every answer must be
# the Ruby's decision.
#
# Whether a perturbed run settles is the fuzz pass's verdict
# (spec/services/work_engine/simulation/fuzz_pass_spec.rb), not this spec's:
# a run that stalls or errors still yields observations up to that point.
#
# FORMAL_FUZZ_ITERATIONS and FORMAL_FUZZ_SEED widen or move the sample
# locally; a disagreement prints the iteration's injected events, and
# `bin/simulator --fuzz --seed <seed> --iteration <i>` replays the run.
RSpec.describe "Simulator model conformance under fuzzing", :work_engine_simulation_assertions, :lean_oracle,
  if: LeanOracle.available? do
  self.use_transactional_tests = false

  FORMAL_FUZZ_SEED = Integer(ENV.fetch("FORMAL_FUZZ_SEED", 20_261_205))
  FORMAL_FUZZ_ITERATIONS = Integer(ENV.fetch("FORMAL_FUZZ_ITERATIONS", 40))

  around do |example|
    Dir.mktmpdir("formal_simulator_fuzz") do |dir|
      @dir = Pathname(dir)
      Rails.logger.silence do
        PerformanceLogging.suppress { example.run }
      end
    end
  end

  FORMAL_FUZZ_ITERATIONS.times do |index|
    it "agrees with every simulator model in fuzz iteration #{index} (seed #{FORMAL_FUZZ_SEED})" do
      recorders = FormalSimulators::RECORDERS.map { |recorder| recorder.new(self) }
      recorders.each(&:install)
      observer = ->(tick) { recorders.each { |r| r.tick(tick) } }
      runner = lambda do |file|
        WorkEngine::Simulation::ScenarioExecution.wrap do
          WorkEngine::Simulation::ScenarioRunner.call(path: file, invariants: false, tick_observer: observer)
        end
      end

      out = StringIO.new
      iterations, = WorkEngine::Simulation::Fuzz::Fuzzer.call(
        paths: LeanOracle.simulation_scenarios.values, seed: FORMAL_FUZZ_SEED, only_iteration: index,
        shrink: false, output_dir: @dir, out:, runner:
      )

      mismatches = recorders.flat_map do |recorder|
        answers = LeanOracle.answers(recorder.model, recorder.observations.map(&:input))
        recorder.observations.zip(answers).filter_map { |observation, answer| recorder.mismatch(observation, answer) }
          .map { |message| "#{recorder.model}: #{message}" }
      end
      FormalSimulators.coverage&.call("fuzz #{index}", recorders)

      expect(iterations.size).to eq(1)
      expect(mismatches).to be_empty, [ out.string, *mismatches.first(10) ].join("\n")
    end
  end
end
