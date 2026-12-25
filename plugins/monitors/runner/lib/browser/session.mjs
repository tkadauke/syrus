import { createRequire } from "node:module";
import { existsSync } from "node:fs";
import { hostKey } from "../steps/http.mjs";
import { startAllowListProxy } from "./proxy.mjs";

// The headless browser of one run (DOC-49 4.1). It is started on first use,
// shared by the browser steps and `ctx.page` of the run, and closed when the
// run ends. Every request the page makes is held to the target's allow-list
// before it leaves the process; a request to any other host is aborted and
// recorded as a violation, which is how a refused navigation is told from a
// network failure. Nothing here reads an error message.
const LOG_ENTRY_LIMIT = 500;
const BROWSER_PATH = "/opt/syrus-browser/chromium";
const GLOBAL_MODULE_DIRS = ["/usr/local/lib/node_modules", "/usr/lib/node_modules", "/opt/node/lib/node_modules"];

const sessions = new Set();

// Closes every browser this process started. The runner calls it on every
// path out of a run.
export async function closeAllBrowsers() {
  await Promise.allSettled([...sessions].map((session) => session.close()));
}

// Whether a definition contains a browser step, in its steps, teardown or as
// the step a poll repeats.
export function usesBrowser(definition) {
  const isBrowser = (step) => step?.type === "browser" || (step?.type === "poll" && isBrowser(step.config?.step));
  return [...(definition?.steps ?? []), ...(definition?.teardown ?? [])].some(isBrowser);
}

function loadPlaywright(env) {
  const require = createRequire(import.meta.url);
  const searchPaths = [env.MONITORS_PLAYWRIGHT_PATH, ...GLOBAL_MODULE_DIRS].filter(Boolean);
  for (const name of ["playwright", "playwright-core"]) {
    for (const paths of [undefined, searchPaths]) {
      try {
        return require(paths ? require.resolve(name, { paths }) : name);
      } catch (error) {
        if (error?.code !== "MODULE_NOT_FOUND") throw error;
      }
    }
  }
  return null;
}

export class BrowserUnavailable extends Error {
  constructor() {
    super("no browser is available on this worker");
    this.name = "BrowserUnavailable";
  }
}

export class BrowserSession {
  constructor({ target, env = process.env, launch } = {}) {
    this.target = target;
    this.env = env;
    this.launchOverride = launch;
    this.allowed = new Set((target.allowed_hosts ?? []).map((host) => host.toLowerCase()));
    this.browser = null;
    this.context = null;
    this.page = null;
    this.violations = [];
    this.refused = new Set();
    this.proxy = null;
    this.navigationFailure = null;
    this.resetLogs();
    sessions.add(this);
  }

  resetLogs() {
    this.console = [];
    this.network = [];
    this.dropped = { console: 0, network: 0 };
  }

  hostAllowed(url) {
    if (url.protocol !== "http:" && url.protocol !== "https:") return false;
    return this.allowed.has(hostKey(url));
  }

  async start() {
    if (this.page) return this.page;
    const launch = this.launchOverride ?? (await this.defaultLaunch());
    this.proxy = await startAllowListProxy({ allowed: this.allowed, onRefused: (key) => this.refused.add(key) });
    // Loopback goes through the proxy too, so the allow-list holds there as well.
    this.browser = await launch({ proxy: { server: this.proxy.url, bypass: "<-loopback>" } });
    this.context = await this.browser.newContext({ serviceWorkers: "block", acceptDownloads: false, viewport: { width: 1280, height: 800 } });
    await this.context.route("**/*", (route) => this.guard(route));
    await this.context.routeWebSocket?.(/.*/, (socket) => {
      let allowed = false;
      try { allowed = this.hostAllowed(new URL(socket.url())); } catch { allowed = false; }
      if (allowed) socket.connectToServer();
      else {
        this.log("network", { method: "GET", url: socket.url(), blocked: true });
        socket.close();
      }
    });
    this.page = await this.context.newPage();
    this.page.on("console", (message) => this.log("console", { type: message.type(), text: message.text() }));
    this.page.on("pageerror", (error) => this.log("console", { type: "pageerror", text: error?.name ?? "Error" }));
    this.page.on("response", (response) => this.log("network", { method: response.request().method(), url: response.url(), status: response.status() }));
    this.page.on("requestfailed", (request) => {
      const failure = request.failure()?.errorText ?? "failed";
      if (request.isNavigationRequest()) this.navigationFailure = { url: request.url(), error_class: failure };
      this.log("network", { method: request.method(), url: request.url(), failed: failure });
    });
    return this.page;
  }

  async defaultLaunch() {
    const playwright = loadPlaywright(this.env);
    if (!playwright) throw new BrowserUnavailable();
    const configured = this.env.MONITORS_BROWSER_PATH;
    const executablePath = configured || (existsSync(BROWSER_PATH) ? BROWSER_PATH : undefined);
    return ({ proxy }) => playwright.chromium.launch({ headless: true, executablePath, proxy, args: ["--no-sandbox", "--disable-dev-shm-usage"] });
  }

  async guard(route) {
    let url;
    try { url = new URL(route.request().url()); } catch { return route.abort("blockedbyclient"); }
    // data: and blob: URLs name no host; about:blank is the page's own start.
    if (url.protocol === "data:" || url.protocol === "blob:" || url.protocol === "about:") return route.continue();
    if (!this.hostAllowed(url)) {
      this.recordViolation(url.toString(), { navigation: route.request().isNavigationRequest() });
      this.log("network", { method: route.request().method(), url: url.toString(), blocked: true });
      return route.abort("blockedbyclient");
    }
    const headers = this.extraHeaders;
    return headers && Object.keys(headers).length ? route.continue({ headers: { ...route.request().headers(), ...headers } }) : route.continue();
  }

  // Only a refused navigation fails a step; a refused sub-request (an image,
  // a script, a socket) is kept in the network log as blocked.
  recordViolation(urlText, { navigation = false } = {}) {
    if (!navigation) return;
    try {
      this.violations.push(hostKey(new URL(urlText)));
    } catch {
      this.violations.push("unparseable");
    }
  }

  log(kind, entry) {
    const list = this[kind];
    if (list.length >= LOG_ENTRY_LIMIT) {
      this.dropped[kind] += 1;
      return;
    }
    list.push({ at: new Date().toISOString(), ...entry });
  }

  // The first host a request was refused for since the last call, or null.
  takeViolation() {
    const [first] = this.violations.splice(0);
    return first ?? null;
  }

  // The failed navigation since the last call, or null. A navigation the
  // proxy refused (a redirect off the allow-list) is a refused host, not a
  // network failure: its violation is returned in place of a failure.
  takeNavigationFailure() {
    const failure = this.navigationFailure;
    this.navigationFailure = null;
    if (!failure) return null;
    try {
      const key = hostKey(new URL(failure.url));
      if (this.refused.has(key)) this.violations.push(key);
    } catch { /* an unparseable URL is not a refusal */ }
    return failure;
  }

  // The console and network logs since the last call, as artifacts.
  takeLogArtifacts() {
    const artifacts = [];
    const entries = { console_log: this.console, network_log: this.network };
    const dropped = { console_log: this.dropped.console, network_log: this.dropped.network };
    for (const [kind, list] of Object.entries(entries)) {
      if (list.length === 0) continue;
      artifacts.push({
        kind,
        content_type: "application/json",
        content: JSON.stringify({ entries: list, dropped: dropped[kind] }, null, 2),
      });
    }
    this.resetLogs();
    return artifacts;
  }

  async screenshot() {
    const data = await this.page.screenshot({ type: "png", fullPage: false });
    return { kind: "screenshot", content_type: "image/png", content_base64: data.toString("base64") };
  }

  async close() {
    sessions.delete(this);
    const browser = this.browser;
    const proxy = this.proxy;
    this.browser = this.context = this.page = this.proxy = null;
    await browser?.close().catch(() => {});
    await proxy?.close();
  }
}

// The one session of the process, bound to the run's target on first use.
let current = null;
export function sessionFor(context) {
  if (!current) {
    current = new BrowserSession({ target: context.target, env: context.env ?? process.env, launch: context.browserLaunch });
  }
  return current;
}

export async function resetSession() {
  const session = current;
  current = null;
  await session?.close();
}

// The session if one was started, without starting one.
export const activeSession = () => current;
