import { readFileSync } from "node:fs";
import { stepEnabled } from "../../runner/lib/step_state.mjs";

const input = JSON.parse(readFileSync(0, "utf8"));
process.stdout.write(JSON.stringify({ execution_enabled: stepEnabled(input.step, new Date(input.now)) }));
