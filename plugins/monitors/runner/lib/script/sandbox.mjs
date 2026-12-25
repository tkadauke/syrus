import { spawn } from "node:child_process";
import { readFile } from "node:fs/promises";
import module from "node:module";
import { fileURLToPath } from "node:url";
import { OPERATORS } from "../compare.mjs";
import { scriptOutcome } from "./outcome.mjs";

const CHILD_PATH = fileURLToPath(new URL("./sandbox_child.mjs", import.meta.url));
const COMPARE_PATH = fileURLToPath(new URL("../compare.mjs", import.meta.url));
const PRELUDE_PATH = fileURLToPath(new URL("./prelude.js", import.meta.url));

export const DEFAULT_MEMORY_MB = 128;
const LOG_LINE_LIMIT = 1000;
const LOG_BYTES_LIMIT = 1024 * 1024;
const OUTPUT_BYTES_LIMIT = 64 * 1024 * 1024;
const EVIDENCE_CALL_LIMIT = 10;

let preludeSource;
const prelude = async () => (preludeSource ??= await readFile(PRELUDE_PATH, "utf8"));

// TypeScript is checked when a version is saved; at run time its types are
// only erased. Syntax Node cannot erase is a script error like any other throw.
export function stripTypes(source) {
  return module.stripTypeScriptTypes(source, { mode: "strip" });
}

// Runs `files` (module name => TypeScript source) in a sandbox process and
// calls `entry.export` of `entry.module` with the script context and `args`.
// `host` serves what the script may ask of the world, `host.http(options)`
// and `host.sleep(ms)`, and keeps the allow-list, the credentials and the
// redaction. Returns the typed outcome with its fields, the script's log
// lines, the variables it wrote and the request evidence it caused.
export async function runInSandbox({ files, entry, args = [], context, host, deadlineMs, memoryMb = DEFAULT_MEMORY_MB, http = true, page = false, spawnChild = spawn }) {
  const termination = { deadlineExceeded: false, deadlineMs, expectation: null, thrown: null, hostFailure: null, exit: null, lastState: { state: "script_running" } };
  const logs = [];
  const vars = {};
  const evidence = [];
  let logBytes = 0;

  let sources;
  try {
    sources = Object.fromEntries(Object.entries(files).map(([name, source]) => [name, stripTypes(source)]));
  } catch (error) {
    termination.thrown = { error_class: error?.code ?? error?.constructor?.name ?? "Error", stack: String(error?.stack ?? error) };
    return finish(termination, logs, vars, evidence);
  }

  const child = spawnChild(process.execPath, [
    "--permission", `--allow-fs-read=${CHILD_PATH}`, `--allow-fs-read=${COMPARE_PATH}`,
    "--experimental-vm-modules", "--disable-warning=ExperimentalWarning",
    `--max-old-space-size=${memoryMb}`, CHILD_PATH,
  ], { env: {}, cwd: "/", stdio: ["pipe", "pipe", "ignore"] });

  let done = false;
  const exited = new Promise((resolve) => {
    child.once("close", (code, signal) => resolve({ code, signal }));
    child.once("error", (error) => resolve({ code: error?.code ?? null, signal: null }));
  });
  const write = (message) => {
    if (!child.stdin.destroyed) child.stdin.write(`${JSON.stringify(message)}\n`, () => {});
  };
  child.stdin.on("error", () => {});

  const startedAt = performance.now();
  const remaining = () => Math.max(1, Math.ceil(deadlineMs - (performance.now() - startedAt)));
  const timer = setTimeout(() => {
    termination.deadlineExceeded = true;
    termination.lastState = { state: "script_running", log_lines: logs.length };
    child.kill("SIGKILL");
  }, deadlineMs);

  const answer = async (message) => {
    try {
      if (message.op === "sleep") {
        const ms = Math.min(Math.max(0, Number(message.args.ms) || 0), remaining());
        await host.sleep(ms);
        return write({ t: "reply", id: message.id, ok: true, value: null });
      }
      const outcome = message.op === "page" ? await host.page(message.args, { budgetMs: remaining() }) : await host.http(message.args, { budgetMs: remaining() });
      if (outcome.failure && evidence.length < EVIDENCE_CALL_LIMIT * 2) evidence.push(...outcome.artifacts);
      if (outcome.failure) {
        termination.hostFailure ??= outcome.failure;
        return write({ t: "reply", id: message.id, ok: false, subject: failureSubject(outcome.failure) });
      }
      if (evidence.length < EVIDENCE_CALL_LIMIT * 2) evidence.push(...outcome.artifacts);
      write({ t: "reply", id: message.id, ok: true, value: message.op === "page" ? outcome.value : outcome.response });
    } catch (error) {
      const subject = error?.subject ?? "http_request";
      termination.hostFailure ??= { outcome: "setup_failed", fields: { subject } };
      write({ t: "reply", id: message.id, ok: false, subject });
    }
  };

  let outputBytes = 0;
  const tasks = [];
  let buffer = "";
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", (chunk) => {
    outputBytes += chunk.length;
    if (outputBytes > OUTPUT_BYTES_LIMIT) return child.kill("SIGKILL");
    buffer += chunk;
    let newline;
    while ((newline = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      let message;
      try { message = JSON.parse(line); } catch { continue; }
      switch (message.t) {
        case "call": tasks.push(answer(message)); break;
        case "log":
          if (logs.length < LOG_LINE_LIMIT && logBytes < LOG_BYTES_LIMIT) { logs.push(message.line); logBytes += message.line.length; }
          break;
        case "var": vars[message.name] = message.value; break;
        case "expectation_failed": termination.expectation ??= message.fields; break;
        case "done": termination.thrown = message.thrown; done = true; break;
        default: break;
      }
    }
  });

  write({
    t: "init", prelude: await prelude(), files: sources, entry,
    context: { vars: context.vars, run: context.run, target: context.target, operators: OPERATORS, logLimit: LOG_LINE_LIMIT, http, page, args },
  });

  const exit = await exited;
  clearTimeout(timer);
  await Promise.allSettled(tasks);
  if (!done && !termination.deadlineExceeded) termination.exit = exit;
  return finish(termination, logs, vars, evidence);
}

function failureSubject(failure) {
  return failure.fields?.subject ?? failure.fields?.host ?? failure.outcome;
}

function finish(termination, logs, vars, evidence) {
  return { ...scriptOutcome(termination), logs, vars, evidence };
}
