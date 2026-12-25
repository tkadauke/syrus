// Evaluated inside the sandbox's vm context, which has no `process`,
// `require`, `fetch` or timers. It builds the `ctx` a script receives out of
// objects created in this context, and keeps the only reference to the host
// bridge in a closure the script cannot reach. Every value crossing the bridge
// is a JSON string, so no host object ever reaches the script.
(function (bridge, initJson) {
  "use strict";
  const init = JSON.parse(initJson);
  const post = (message) => bridge(JSON.stringify(message));
  const pending = new Map();
  let nextId = 1;
  let logLines = 0;

  class HostFailure extends Error {
    constructor(subject) {
      super("host failure: " + subject);
      this.name = "HostFailure";
    }
  }

  const call = (op, args) =>
    new Promise((resolve, reject) => {
      const id = nextId++;
      pending.set(id, { resolve, reject });
      post({ t: "call", id, op, args });
    });

  const deliver = (replyJson) => {
    const reply = JSON.parse(replyJson);
    const waiter = pending.get(reply.id);
    if (!waiter) return;
    pending.delete(reply.id);
    if (reply.ok) waiter.resolve(reply.value);
    else waiter.reject(new HostFailure(reply.subject));
  };

  const scalar = (value) => typeof value === "string" || typeof value === "number" || typeof value === "boolean";
  const vars = new Proxy(Object.assign(Object.create(null), init.vars), {
    set(target, name, value) {
      if (typeof name !== "string" || !scalar(value)) throw new TypeError("ctx.vars holds strings, numbers and booleans");
      target[name] = value;
      post({ t: "var", name, value });
      return true;
    },
    deleteProperty() { throw new TypeError("ctx.vars entries cannot be deleted"); },
  });

  const OPERATORS = init.operators;
  class ExpectationFailed extends Error {
    constructor(label) {
      super("expectation failed: " + label);
      this.name = "ExpectationFailed";
    }
  }
  // ctx.expect(actual, label).equals(expected), .contains(x), .number_at_least(n), ...
  const expect = (actual, label) => {
    const name = label === undefined ? "expect" : String(label);
    const matcher = Object.create(null);
    for (const operator of OPERATORS) {
      matcher[operator] = (expected) => {
        const held = bridge(JSON.stringify({ t: "expect", operator, actual: actual === undefined ? null : actual, found: actual !== undefined, expected: expected === undefined ? null : expected, label: name }));
        if (held !== "ok") throw new ExpectationFailed(name);
      };
    }
    return matcher;
  };

  const text = (value) => (typeof value === "string" ? value : JSON.stringify(value));
  const ctx = {
    vars,
    expect,
    log: (...values) => {
      if (logLines >= init.logLimit) return;
      logLines += 1;
      post({ t: "log", line: values.map(text).join(" ") });
    },
    sleep: (ms) => call("sleep", { ms: Number(ms) }),
    run: init.run,
    target: init.target,
    // The run's browser page when the monitor has a browser step.
    page: null,
  };
  if (init.page) {
    const pageCall = (op, args) => call("page", Object.assign({ op }, args));
    ctx.page = {
      goto: (target) => pageCall("goto", typeof target === "string" && target.startsWith("/") ? { path: target } : { url: String(target) }),
      fill: (selector, value) => pageCall("fill", { selector, value }),
      select: (selector, value) => pageCall("select", { selector, value }),
      click: (selector) => pageCall("click", { selector }),
      waitFor: (selector) => pageCall("waitFor", { selector }),
      text: (selector) => pageCall("text", { selector }),
      count: (selector) => pageCall("count", { selector }),
      isVisible: (selector) => pageCall("isVisible", { selector }),
      url: () => pageCall("url", {}),
      screenshot: () => pageCall("screenshot", {}),
    };
  }
  if (init.http) {
    ctx.http = {
      request: async (options) => {
        const response = await call("http", JSON.parse(JSON.stringify(options ?? {})));
        return {
          status: response.status,
          ok: response.status >= 200 && response.status < 300,
          headers: response.headers,
          body: response.body,
          json: () => JSON.parse(response.body),
        };
      },
    };
  }

  const describe = (error) => {
    try {
      const errorClass = error !== null && typeof error === "object" ? (error.constructor && error.constructor.name) || error.name || "Object" : typeof error;
      const stack = error !== null && typeof error === "object" && typeof error.stack === "string" ? error.stack : String(error);
      return JSON.stringify({ error_class: String(errorClass), stack: stack.slice(0, 16384) });
    } catch (_ignored) {
      return JSON.stringify({ error_class: "Error", stack: "" });
    }
  };

  return { ctx, args: init.args, deliver, describe };
});
