#!/usr/bin/env node
// The monitor runner: one process executes one monitor run, start to finish,
// from the definition its supervisor hands it. It reports only through the
// four runner operations (start, record a step result, attach an artifact,
// finish) and has no other way into Syrus.
import { executeRun, loadExecutors } from "./lib/execute_run.mjs";
import { openRpc } from "./lib/rpc.mjs";

const rpc = openRpc();
try {
  const executors = await loadExecutors();
  await executeRun(rpc, executors);
  rpc.close();
} catch (error) {
  console.error(error?.stack ?? String(error));
  rpc.close();
  process.exitCode = 1;
}
