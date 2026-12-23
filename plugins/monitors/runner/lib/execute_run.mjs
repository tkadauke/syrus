import { stepEnabled } from "./step_state.mjs";

// What this runner can execute, by step type. Built-in step types register
// here as they are added; a supervisor may add more for a run through
// MONITORS_RUNNER_EXECUTORS (a module exporting `executors`).
export async function loadExecutors(env = process.env) {
  const executors = {};
  if (env.MONITORS_RUNNER_EXECUTORS) {
    const extra = await import(env.MONITORS_RUNNER_EXECUTORS);
    Object.assign(executors, extra.executors);
  }
  return executors;
}

// A step that cannot be executed or whose executor threw is classified here,
// where it happened, as a typed outcome.
async function executeStep(step, executors, context) {
  const executor = executors[step.type];
  if (!executor) {
    return { outcome: "setup_failed", fields: { subject: `step_type:${step.type}` }, artifacts: [] };
  }
  try {
    const result = await executor.execute(step, context);
    return { artifacts: [], ...result };
  } catch (error) {
    return {
      outcome: "script_error",
      fields: { error_class: error?.constructor?.name ?? "Error", stack: String(error?.stack ?? error) },
      artifacts: [],
    };
  }
}

const skipped = (reason) => ({ outcome: "skipped", fields: { reason }, artifacts: [] });

// Executes one run from its definition, start to finish: the steps in order,
// then the teardown steps whatever happened. Reports each result through `api`.
export async function executeRun(api, executors) {
  const run = await api.start();
  const definition = run.definition;
  const context = { target: run.target, run: { id: run.run_id, trigger: run.trigger, targetRevision: run.target_revision } };
  let position = 0;
  let failed = false;
  let cancelRequested = false;

  const report = async (step, phase, execution, startedAt) => {
    const reply = await api.recordStepResult({
      step_id: step.id,
      phase,
      position: position++,
      outcome: execution.outcome,
      fields: execution.fields,
      duration_ms: Math.max(0, Math.round(performance.now() - startedAt)),
    });
    for (const artifact of execution.artifacts) {
      await api.attachArtifact({ step_id: step.id, phase, ...artifact });
    }
    if (reply.cancel_requested) cancelRequested = true;
    return execution.outcome;
  };

  for (const step of definition.steps) {
    const startedAt = performance.now();
    let execution;
    if (cancelRequested || failed) execution = skipped("earlier_step_failed");
    else if (!stepEnabled(step)) execution = skipped("step_disabled");
    else execution = await executeStep(step, executors, context);

    const outcome = await report(step, "steps", execution, startedAt);
    if (outcome !== "passed" && outcome !== "skipped") failed = true;
  }

  for (const step of definition.teardown ?? []) {
    const startedAt = performance.now();
    const execution = stepEnabled(step) ? await executeStep(step, executors, context) : skipped("step_disabled");
    await report(step, "teardown", execution, startedAt);
  }

  return api.finish({ outcome: cancelRequested ? "cancelled" : "completed" });
}
