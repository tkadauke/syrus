import net from "node:net";
import { substitute } from "../vars.mjs";
import { SetupError } from "../errors.mjs";

const errorClass = (error) => error?.code ?? error?.constructor?.name ?? "Error";

export function connect(config, context, onConnect) {
  const resolved = substitute(config, context.vars);
  const timeout = resolved.timeout_ms ?? 10_000;
  const host = String(resolved.host).toLowerCase();
  const key = `${host}:${resolved.port}`;
  if (!(context.target.allowed_hosts ?? []).map((value) => value.toLowerCase()).some((value) => value === host || value === key)) throw new SetupError(`host:${key}`);
  return new Promise((resolve) => {
    const socket = net.connect({ host: resolved.host, port: resolved.port });
    let settled = false;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      socket.destroy();
      resolve(value);
    };
    socket.setTimeout(timeout);
    socket.once("connect", () => onConnect ? onConnect(socket, finish, resolved) : finish({ result: { latency_ms: 0 }, artifacts: [] }));
    socket.once("timeout", () => finish({ failure: { outcome: "timeout", fields: { deadline: timeout, last_state: { state: "connecting" } } }, artifacts: [] }));
    socket.once("error", (error) => finish({ failure: { outcome: "unreachable", fields: { host: `${resolved.host}:${resolved.port}`, error_class: errorClass(error) } }, artifacts: [] }));
  });
}

export const tcp = {
  observe(step, context) {
    const started = performance.now();
    return connect(step.config, context).then((observation) => {
      if (observation.result) observation.result.latency_ms = Math.max(0, Math.round(performance.now() - started));
      return observation;
    });
  },
};
