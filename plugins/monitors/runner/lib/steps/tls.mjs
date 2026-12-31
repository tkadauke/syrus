import { isIP } from "node:net";
import tlsModule from "node:tls";
import { substitute } from "../vars.mjs";
import { SetupError } from "../errors.mjs";

const errorClass = (error) => error?.code ?? error?.constructor?.name ?? "Error";

export const tls = {
  observe(step, context) {
    const config = substitute(step.config, context.vars);
    const port = config.port ?? 443;
    const host = String(config.host).toLowerCase();
    const key = `${host}:${port}`;
    if (!(context.target.allowed_hosts ?? []).map((value) => value.toLowerCase()).some((value) => value === host || value === key)) throw new SetupError(`host:${key}`);
    const timeout = config.timeout_ms ?? 10_000;
    const started = performance.now();
    return new Promise((resolve) => {
      // SNI names a host, never an address (RFC 6066), and Node refuses an IP
      // literal as servername outright, so an address target sends none.
      const servername = isIP(String(config.host)) ? undefined : config.host;
      const socket = tlsModule.connect({ host: config.host, port, servername, rejectUnauthorized: false });
      let settled = false;
      const finish = (value) => {
        if (settled) return;
        settled = true;
        socket.destroy();
        resolve(value);
      };
      socket.setTimeout(timeout);
      socket.once("secureConnect", () => {
        const certificate = socket.getPeerCertificate();
        const expiresAt = Date.parse(certificate.valid_to);
        if (!certificate.valid_to || Number.isNaN(expiresAt)) {
          finish({ failure: { outcome: "setup_failed", fields: { subject: "certificate:not_after" } }, artifacts: [] });
          return;
        }
        finish({ result: {
          expiry_days: (expiresAt - Date.now()) / 86_400_000,
          not_after: new Date(expiresAt).toISOString(),
          subject: certificate.subject ?? {},
          issuer: certificate.issuer ?? {},
          latency_ms: Math.max(0, Math.round(performance.now() - started)),
        }, artifacts: [] });
      });
      socket.once("timeout", () => finish({ failure: { outcome: "timeout", fields: { deadline: timeout, last_state: { state: "tls_handshake" } } }, artifacts: [] }));
      socket.once("error", (error) => finish({ failure: { outcome: "unreachable", fields: { host: `${config.host}:${port}`, error_class: errorClass(error) } }, artifacts: [] }));
    });
  },
  extract(extract, result) {
    if (extract.source === "expiry_days") return { found: true, value: result.expiry_days };
    return { found: false };
  },
};
