// The runner's only way out: one JSON object per line on stdout, answered on
// stdin by the process that supervises it. stdout belongs to this protocol, so
// anything an executor prints goes to stderr instead.
import readline from "node:readline";

export class RefusedError extends Error {
  constructor(operation, refusals) {
    super(`${operation} refused: ${refusals.map((refusal) => refusal.code).join(", ")}`);
    this.name = "RefusedError";
    this.operation = operation;
    this.refusals = refusals;
  }
}

export function openRpc({ input = process.stdin, output = process.stdout } = {}) {
  console.log = (...args) => console.error(...args);
  const pending = new Map();
  let nextId = 1;
  const lines = readline.createInterface({ input });

  lines.on("line", (line) => {
    const message = JSON.parse(line);
    const waiter = pending.get(message.id);
    if (!waiter) return;
    pending.delete(message.id);
    if (message.ok) waiter.resolve(message.value);
    else waiter.reject(new RefusedError(waiter.operation, message.refusals ?? []));
  });
  lines.on("close", () => {
    for (const waiter of pending.values()) waiter.reject(new Error("the supervisor closed the channel"));
    pending.clear();
  });

  const call = (operation, args = {}) =>
    new Promise((resolve, reject) => {
      const id = nextId++;
      pending.set(id, { resolve, reject, operation });
      output.write(`${JSON.stringify({ id, op: operation, args })}\n`);
    });

  return {
    start: () => call("start"),
    credentialedRequest: (args) => call("credentialed_request", args),
    recordStepResult: (args) => call("record_step_result", args),
    attachArtifact: (args) => call("attach_artifact", args),
    finish: (args) => call("finish", args),
    close: () => lines.close(),
  };
}
