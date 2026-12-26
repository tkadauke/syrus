import { makeRedactor } from "./redact.mjs";
import { builtinExecutors } from "./step_runner.mjs";
import { stepEnabled } from "./step_state.mjs";

// What this runner can execute, by step type: the built-in steps, plus any a
// supervisor adds for a run through MONITORS_RUNNER_EXECUTORS (a module
// exporting `executors`).
export async function loadExecutors(env = process.env) {
  const executors = { ...builtinExecutors };
  if (env.MONITORS_RUNNER_EXECUTORS) {
    const extra = await import(env.MONITORS_RUNNER_EXECUTORS);
    Object.assign(executors, extra.executors);
  }
  return executors;
}

// Every stored value is redacted here, in the process that saw the secret,
// before it is reported. Binary evidence is left as it is.
function redactExecution(execution, redact) {
  return {
    ...execution,
    fields: redact(execution.fields ?? {}),
    artifacts: (execution.artifacts ?? []).map((artifact) =>
      typeof artifact.content === "string" ? { ...artifact, content: redact(artifact.content) } : artifact,
    ),
  };
}

// A step that cannot be executed or whose executor threw is classified here,
// where it happened, as a typed outcome.
async function executeStep(step, executors, context) {
  const executor = executors[step.type];
  if (!executor) {
    return { outcome: "setup_failed", fields: { subject: `step_type:${step.type}` }, artifacts: [] };
  }
  const heartbeatTimer = Number.isFinite(context.heartbeatIntervalMs) && context.heartbeatIntervalMs > 0
    ? setInterval(() => context.heartbeat().catch((error) => console.error(error?.stack ?? String(error))), context.heartbeatIntervalMs)
    : undefined;
  const heartbeatExpiry = heartbeatTimer && Number.isFinite(context.heartbeatBudgetMs) && context.heartbeatBudgetMs > 0
    ? setTimeout(() => clearInterval(heartbeatTimer), context.heartbeatBudgetMs)
    : undefined;
  try {
    const result = await executor.execute(step, context);
    return redactExecution({ artifacts: [], ...result }, context.redact);
  } catch (error) {
    return redactExecution({
      outcome: "script_error",
      fields: { error_class: error?.constructor?.name ?? "Error", stack: String(error?.stack ?? error) },
      artifacts: [],
    }, context.redact);
  } finally {
    clearInterval(heartbeatTimer);
    clearTimeout(heartbeatExpiry);
  }
}

const skipped = (reason) => ({ outcome: "skipped", fields: { reason }, artifacts: [] });

// Executes one run from its definition, start to finish: the steps in order,
// then the teardown steps whatever happened. Reports each result through `api`.
export async function executeRun(api, executors, runtime = {}) {
  const run = await api.start();
  const definition = run.definition;
  const context = {
    target: run.target,
    run: { id: run.run_id, trigger: run.trigger, targetRevision: run.target_revision },
    vars: { ...(definition.variables ?? {}) },
    credentials: run.credentials ?? {},
    modules: run.modules ?? {},
    redact: makeRedactor(run.secrets ?? []),
    fetch: runtime.fetch ?? globalThis.fetch,
    sleep: runtime.sleep ?? ((ms) => new Promise((resolve) => setTimeout(resolve, ms))),
    heartbeat: api.heartbeat,
    heartbeatIntervalMs: api.heartbeatIntervalMs,
    heartbeatBudgetMs: api.heartbeatBudgetMs,
  };
  let position = 0;
  let failed = false;
  let cancelRequested = false;

  const runMainSteps = async () => {
    for (const step of definition.steps) {
      const startedAt = performance.now();
      let execution;
      if (cancelRequested || failed) execution = skipped("earlier_step_failed");
      else if (!stepEnabled(step)) execution = skipped("step_disabled");
      else execution = await executeStep(step, executors, context);

      const outcome = await report(step, "steps", execution, startedAt);
      if (outcome !== "passed" && outcome !== "skipped") failed = true;
    }
  };

  const runTeardown = async () => {
    for (const step of definition.teardown ?? []) {
      const startedAt = performance.now();
      const execution = stepEnabled(step) ? await executeStep(step, executors, context) : skipped("step_disabled");
      await report(step, "teardown", execution, startedAt);
    }
  };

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

  // Teardown runs on every path out of the main steps: they passed, one
  // failed or timed out, the run was asked to stop, or something unexpected
  // was thrown. Its results are recorded in their own phase and never decide
  // the run (DOC-49 section 4, Teardown; formal/MonitorsModel/Teardown.lean).
  try {
    await runMainSteps();
  } finally {
    await runTeardown();
  }

  return api.finish({ outcome: cancelRequested ? "cancelled" : "completed" });
}
