// Pauses for a fixed time. Its result carries the time it took, so a latency
// assertion applies to it like any other step.
export const wait = {
  async observe(step, context) {
    const startedAt = performance.now();
    await context.sleep(step.config.duration_ms);
    return { result: { type: "wait", latency_ms: Math.round(performance.now() - startedAt) }, artifacts: [] };
  },
  extract: () => null,
};
