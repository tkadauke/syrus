const pass = { outcome: "passed", fields: {}, artifacts: [] };

const execute = async (step) => {
  if (process.env.PACK_FAIL_DIRECT === "1" && step.id === "direct_job") {
    return { outcome: "assertion_failed", fields: { assertion: "job state", expected: "implemented", actual: "failed", observed_at: "script" }, artifacts: [] };
  }
  return pass;
};

// The pack contract specs replace network/browser execution with deterministic
// Syrus and GitHub responses while retaining the real run/teardown engine.
export const executors = {
  browser: { execute },
  http: { execute },
  poll: { execute },
  script: { execute },
};
