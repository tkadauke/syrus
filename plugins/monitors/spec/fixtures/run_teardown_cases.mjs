// Runs the real executeRun over every case on stdin (JSON) with an in-memory
// runner API and a step type whose outcome the case names. Writes, per case,
// the outcomes it recorded in each phase and how it finished. The spec feeds
// the recorded results to the real RunnerApi to see how the run is decided.
import { readFileSync } from "node:fs";
import { executeRun } from "../../runner/lib/execute_run.mjs";

const FIELDS = {
  passed: {},
  assertion_failed: { assertion: "a", expected: 1, actual: 2, observed_at: "script" },
  timeout: { deadline: 1, last_state: { state: "script_running" } },
  script_error: { error_class: "Error", stack: "" },
  skipped: { reason: "earlier_step_failed" },
};

const cases = JSON.parse(readFileSync(0, "utf8"));
const results = [];
for (const example of cases) {
  const recorded = { steps: [], teardown: [] };
  let finish = null;
  const step = (outcome, index, prefix) => ({ id: `${prefix}${index}`, type: "scripted", config: { outcome } });
  const definition = {
    steps: example.main.map((outcome, index) => step(outcome, index, "s")),
    teardown: example.teardown.map((outcome, index) => step(outcome, index, "t")),
  };
  const api = {
    start: async () => ({ run_id: 1, trigger: "schedule", definition, target: {}, credentials: {}, secrets: [] }),
    recordStepResult: async (result) => {
      (result.phase === "teardown" ? recorded.teardown : recorded.steps).push(result.outcome);
      return { cancel_requested: result.phase === "steps" && example.cancel_at === result.position };
    },
    attachArtifact: async () => ({}),
    finish: async (arguments_) => { finish = arguments_.outcome; return {}; },
  };
  const executors = { scripted: { execute: async (stepDefinition) => ({ outcome: stepDefinition.config.outcome, fields: FIELDS[stepDefinition.config.outcome] }) } };
  await executeRun(api, executors);
  results.push({ main_recorded: recorded.steps, teardown_recorded: recorded.teardown, finish, fields: FIELDS });
}
process.stdout.write(JSON.stringify(results));
