require "rails_helper"
require_relative "../support/monitor_definitions"

# Conformance (formal/ORACLE.md): dry_run_proof.json exhausts the matching
# target/digest, passed/recent and enabled/executed decisions for one main and
# one teardown step through the real DryRunProof query.
RSpec.describe "DryRunProof model conformance", :monitors do
  FormalConformance.cases("dry_run_proof").each do |example|
    it "matches #{example.except('proved')}" do
      now = Time.zone.local(2027, 1, 4, 12, 0, 0)
      target = create_target(name: "candidate")
      run_target = example["same_target"] ? target : create_target(name: "other")
      main = health_step("id" => "main", "enabled" => example["enabled"][0],
        "disabled_reason" => ("paused" unless example["enabled"][0]))
      teardown = health_step("id" => "cleanup", "enabled" => example["enabled"][1],
        "disabled_reason" => ("paused" unless example["enabled"][1]))
      candidate = definition(main, teardown: [ teardown ])
      run_definition = example["same_definition"] ? candidate : definition(main.merge("config" => main["config"].merge("path" => "/other")), teardown: [ teardown ])
      finished_at = example["recent"] ? now - 1.minute : now - Monitors::DryRunProof::VALIDITY - 1.minute
      run = Monitors::RunLauncher.new.dry_run(target: run_target, definition: run_definition, now: finished_at - 1.minute).value
      # The oracle varies the recorded verdict independently of missing
      # results, including evidence a healthy runner would never produce.
      run.update_columns(state: example["passed"] ? "passed" : "failed", started_at: finished_at - 30.seconds, finished_at: finished_at)
      [ [ "steps", "main" ], [ "teardown", "cleanup" ] ].each_with_index do |(phase, step_id), index|
        next unless example["executed"][index]

        run.step_results.create!(step_id: step_id, phase: phase, position: index,
          outcome: "passed", fields: {}, duration_ms: 1)
      end

      proved = Monitors::DryRunProof.call(target: target, definition: candidate, now: now).nil?

      expect(proved).to eq(example["proved"])
    end
  end
end
