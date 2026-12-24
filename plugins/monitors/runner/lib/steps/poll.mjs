import { firstFailure } from "../assertions.mjs";
import { SetupError } from "../errors.mjs";

// Repeats another step at an interval until the poll step's own assertions
// pass or its deadline runs out. Only the last attempt's evidence is kept. A
// setup failure ends the poll at once, since another attempt cannot fix it.
export function pollStep(stepTypes) {
  return {
    async observe(step, context) {
      const inner = stepTypes[step.config.step?.type];
      if (!inner || step.config.step.type === "poll") throw new SetupError(`step_type:${step.config.step?.type}`);
      const innerStep = { ...step.config.step, id: step.id, assertions: [] };
      const interval = step.config.interval_ms ?? 5_000;
      const deadline = step.config.deadline_ms ?? 60_000;
      const startedAt = performance.now();
      let lastState = { state: "no_attempt" };
      let observation;

      for (;;) {
        // An attempt may not outlive the poll: the inner step caps its own
        // timeout at the time the poll has left.
        const budgetMs = Math.max(1, Math.ceil(deadline - (performance.now() - startedAt)));
        observation = await inner.observe(innerStep, { ...context, budgetMs });
        if (observation.failure) {
          // An attempt cut short by the poll's own deadline says nothing new
          // about the target: keep the last full observation when there is one.
          const cutShort = observation.failure.outcome === "timeout" && performance.now() - startedAt >= deadline;
          if (!cutShort || lastState.state === "no_attempt") lastState = { state: observation.failure.outcome, ...observation.failure.fields };
        } else {
          const failed = firstFailure(step.assertions, observation.result);
          if (!failed) return { ...observation, inner };
          lastState = { state: "assertion_failed", assertion: failed.assertion, actual: failed.actual };
        }
        const remaining = deadline - (performance.now() - startedAt);
        if (remaining <= 0) break;
        await context.sleep(Math.min(interval, remaining));
      }
      return { failure: { outcome: "timeout", fields: { deadline, last_state: lastState } }, artifacts: observation.artifacts };
    },
  };
}
