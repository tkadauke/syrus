import { substitute } from "../vars.mjs";
import { resolveUrl } from "./http.mjs";

const linksIn = (body) => [...String(body).matchAll(/https?:\/\/[^\s<>"']+/g)].map((match) => match[0]);
const matches = (message, wanted) =>
  (!wanted?.subject_contains || String(message.subject ?? "").includes(wanted.subject_contains)) &&
  (!wanted?.from || String(message.from ?? "").toLowerCase() === wanted.from.toLowerCase());

// Test inboxes expose a deliberately small JSON contract at the target:
// GET /api/v1/test-inboxes/:address/messages -> { messages: [{ from, subject, body, ... }] }.
// Newest messages come first. This keeps credentials and transport policy on
// the target while giving the runner deterministic, fixture-friendly values.
export const email = {
  async observe(step, context) {
    const config = substitute(step.config, context.vars);
    const timeout = config.timeout_ms ?? 120_000;
    const deadline = performance.now() + timeout;
    const url = resolveUrl({ path: `/api/v1/test-inboxes/${encodeURIComponent(config.inbox)}/messages` }, context.target);
    let lastState = { state: "empty" };
    do {
      try {
        const requestTimeout = Math.max(1, Math.floor(Math.min(10_000, deadline - performance.now())));
        const response = await context.fetch(url, { redirect: "manual", signal: AbortSignal.timeout(requestTimeout) });
        if (!response.ok) {
          lastState = { state: "http_error", status: response.status };
        } else {
          const payload = await response.json();
          const message = (Array.isArray(payload) ? payload : payload.messages ?? []).find((candidate) => matches(candidate, config.match));
          if (message) {
            const body = String(message.body ?? "");
            const value = { ...message, body, links: Array.isArray(message.links) ? message.links : linksIn(body) };
            return {
              result: { body, json: value, jsonValid: true, links: value.links, latency_ms: Math.max(0, timeout - (deadline - performance.now())) },
              artifacts: [{ kind: "response_body", content: JSON.stringify(value), content_type: "application/json" }],
            };
          }
          lastState = { state: "no_matching_message", count: (payload.messages ?? payload ?? []).length };
        }
      } catch (error) {
        if (error?.name !== "TimeoutError" && error?.name !== "AbortError") {
          return { failure: { outcome: "unreachable", fields: { host: url.host, error_class: error?.code ?? error?.constructor?.name ?? "Error" } }, artifacts: [] };
        }
      }
      if (performance.now() < deadline) await context.sleep(Math.min(1_000, Math.max(0, deadline - performance.now())));
    } while (performance.now() < deadline);
    return { failure: { outcome: "timeout", fields: { deadline: timeout, last_state: lastState } }, artifacts: [] };
  },
  extract(extract, result) {
    if (extract.source === "body") return { found: true, value: result.body };
    if (extract.source === "links") return { found: true, value: result.links };
    return { found: false };
  },
};
