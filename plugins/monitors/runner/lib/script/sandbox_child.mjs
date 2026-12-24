// The process a script runs in. It is started by sandbox.mjs with an empty
// environment, Node's permission model (no file system beyond the two files
// this one needs, no child processes, no workers, no native addons), a heap
// cap, and a fresh vm context for the script itself. The context has no
// `process`, `require`, `fetch` or timers and refuses code generation from
// strings. The only way out is the JSON protocol below on stdout; replies
// arrive on stdin.
import readline from "node:readline";
import vm from "node:vm";
import { test } from "../compare.mjs";

const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const lines = readline.createInterface({ input: process.stdin });
const queue = [];
let waiting = null;
lines.on("line", (line) => {
  if (waiting) {
    const resolve = waiting;
    waiting = null;
    resolve(line);
  } else queue.push(line);
});
const nextLine = () => new Promise((resolve) => (queue.length ? resolve(queue.shift()) : (waiting = resolve)));

const init = JSON.parse(await nextLine());
const context = vm.createContext(Object.create(null), { codeGeneration: { strings: false, wasm: false } });
const inContext = (source) => vm.runInContext(source, context);

// ctx.expect is judged here, synchronously, by the same comparison the
// built-in assertions use. A failed one is reported with its typed fields
// before the script sees it throw.
function judge(request) {
  const observation = { found: request.found, value: request.actual };
  const held = test(request.operator, observation, request.expected);
  if (held) return "ok";
  send({
    t: "expectation_failed",
    fields: {
      assertion: request.label,
      expected: { op: request.operator, value: request.expected },
      actual: request.found ? request.actual : null,
      observed_at: "script",
    },
  });
  return "failed";
}

const bridge = (json) => {
  const message = JSON.parse(json);
  if (message.t === "expect") return judge(message);
  send(message);
  return "";
};

const prelude = vm.runInContext(init.prelude, context);
const { ctx, args, deliver, describe } = prelude(bridge, JSON.stringify(init.context));

lines.removeAllListeners("line");
lines.on("line", (line) => deliver(line));

const modules = new Map();
const forbidden = () => inContext("new Error('dynamic import is not available in monitor scripts')");
for (const [name, source] of Object.entries(init.files)) {
  modules.set(name, new vm.SourceTextModule(source, { context, identifier: name, importModuleDynamically: () => { throw forbidden(); } }));
}

// A stack names the script's own frames; the sandbox's and Node's internal
// ones are dropped so no worker path is stored.
const scriptFrames = (stack) => String(stack ?? "").split("\n").filter((line) => !line.includes(import.meta.url) && !line.includes("node:internal")).join("\n").slice(0, 16384);

let thrown = null;
try {
  for (const module of modules.values()) {
    await module.link((specifier) => {
      const target = modules.get(specifier);
      if (!target) throw new Error(`unknown module ${specifier}`);
      return target;
    });
  }
  const entry = modules.get(init.entry.module);
  await entry.evaluate();
  const fn = entry.namespace[init.entry.export];
  if (typeof fn !== "function") throw new TypeError(`${init.entry.export} is not an exported function`);
  await fn(ctx, ...args);
} catch (error) {
  // Errors from the script are context objects, described inside the context
  // so no getter of theirs runs out here.
  thrown = error !== null && typeof error === "object" && error instanceof Error ? { error_class: error.constructor?.name ?? "Error", stack: scriptFrames(error.stack) } : (({ error_class, stack }) => ({ error_class, stack: scriptFrames(stack) }))(JSON.parse(describe(error)));
}
send({ t: "done", thrown });
process.exit(0);
