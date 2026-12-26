#!/usr/bin/env node
// The monitor runner: one process executes one monitor run, start to finish,
// from the definition its supervisor hands it. It reports only through the
// four runner operations (start, record a step result, attach an artifact,
// finish) and has no other way into Syrus.
import { closeAllBrowsers, usesBrowser } from "./lib/browser/session.mjs";
import { setPageAvailable } from "./lib/script/run.mjs";
import { executeRun, loadExecutors } from "./lib/execute_run.mjs";
import { openRpc } from "./lib/rpc.mjs";

const rpc = openRpc();
const heartbeatIntervalMs = Number.parseInt(process.env.MONITOR_HEARTBEAT_INTERVAL_MS ?? "", 10);
const heartbeatBudgetMs = Number.parseInt(process.env.MONITOR_HEARTBEAT_BUDGET_MS ?? "", 10);
// A script gets `ctx.page` when the monitor has a browser step; the definition
// arrives with the run's start.
const api = {
  ...rpc,
  heartbeatIntervalMs,
  heartbeatBudgetMs,
  start: async () => {
    const run = await rpc.start();
    setPageAvailable(usesBrowser(run.definition));
    return run;
  },
};
try {
  const executors = await loadExecutors();
  await executeRun(api, executors);
  rpc.close();
} catch (error) {
  console.error(error?.stack ?? String(error));
  rpc.close();
  process.exitCode = 1;
} finally {
  // The browser belongs to the run: it is closed on every path out of it.
  await closeAllBrowsers();
}
