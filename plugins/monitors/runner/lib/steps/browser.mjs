import { SetupError } from "../errors.mjs";
import { BrowserUnavailable, sessionFor } from "../browser/session.mjs";
import { credentialHeaders, hostKey, resolveUrl } from "./http.mjs";
import { substitute } from "../vars.mjs";

const DEFAULT_TIMEOUT_MS = 60_000;

// Playwright raises a TimeoutError class when an action's own deadline passes.
const timedOut = (error) => error?.name === "TimeoutError";

export const lastState = (action, extra = {}) => ({ state: "browser_action", action: action.action, ...extra });

// Performs one action on the page. `timeout` is what is left of the step.
export const ACTIONS = {
  async visit(page, action, { context, session, timeout }) {
    const url = resolveUrl({ url: action.url, path: action.path }, context.target);
    await page.goto(url.toString(), { timeout, waitUntil: "load" });
    session.takeNavigationFailure();
  },
  fill: (page, action, { timeout }) => page.locator(action.selector).first().fill(action.value, { timeout }),
  async select(page, action, { timeout }) {
    await page.locator(action.selector).first().selectOption(action.value, { timeout });
  },
  click: (page, action, { timeout }) => page.locator(action.selector).first().click({ timeout }),
  wait_for: (page, action, { timeout }) => page.locator(action.selector).first().waitFor({ state: "visible", timeout }),
};

// Performs one action and returns null when it was done, or the typed failure
// it ended in. Each failure is classified from what the browser reported as a
// structured event: a navigation request the allow-list refused (`setup_failed`
// naming the host), a navigation request that failed (`unreachable`), or the
// action's own deadline (`timeout`). Anything else is a real error and is
// thrown for the caller to report.
export async function performAction(session, page, action, { context, deadline, timeout }) {
  session.takeViolation();
  session.takeNavigationFailure();
  try {
    await ACTIONS[action.action](page, action, { context, session, timeout });
  } catch (error) {
    const setup = error instanceof SetupError ? error.subject : null;
    // Taking the navigation failure first lets a hop the proxy refused count
    // as a refused host.
    const navigation = session.takeNavigationFailure();
    const refused = session.takeViolation();
    if (setup) return { outcome: "setup_failed", fields: { subject: setup } };
    if (refused) return { outcome: "setup_failed", fields: { subject: `host:${refused}` } };
    if (timedOut(error)) {
      return { outcome: "timeout", fields: { deadline, last_state: lastState(action, action.selector ? { selector: action.selector } : { url: page.url() }) } };
    }
    if (navigation) return { outcome: "unreachable", fields: { host: hostKey(new URL(navigation.url)), error_class: navigation.error_class } };
    throw error;
  }
  // A page an action navigated to must stay on an allowed host.
  session.takeNavigationFailure();
  const refused = session.takeViolation();
  return refused ? { outcome: "setup_failed", fields: { subject: `host:${refused}` } } : null;
}

// Leaves the browser's own handle on a result without making it part of the
// stored values: a non-enumerable property is skipped by JSON.
function withPage(result, session) {
  Object.defineProperty(result, "page", { value: session.page, enumerable: false });
  return result;
}

async function texts(page, extracts) {
  const found = {};
  for (const extract of extracts ?? []) {
    if (extract.source !== "text") continue;
    const locator = page.locator(extract.path).first();
    if ((await locator.count()) > 0) found[extract.path] = (await locator.innerText()).trim();
  }
  return found;
}

// Runs the step's actions in order against the run's page. A request to a host
// outside the allow-list is a setup failure naming the host; a failed
// navigation is `unreachable`, classified from the browser's own failure
// event; a deadline is `timeout`. Console and network logs and a screenshot of
// the final page are kept as evidence, whatever happened.
export const browser = {
  async observe(step, context) {
    const config = substitute(step.config, context.vars);
    const budget = Math.min(config.timeout_ms ?? DEFAULT_TIMEOUT_MS, context.budgetMs ?? Infinity);
    const session = sessionFor(context);
    let page;
    try {
      page = await session.start();
    } catch (error) {
      if (error instanceof BrowserUnavailable) throw new SetupError("capability:browser");
      throw error;
    }
    session.extraHeaders = config.credential ? credentialHeaders(config, context) : {};

    const startedAt = performance.now();
    const left = () => Math.max(1, Math.floor(budget - (performance.now() - startedAt)));
    const artifacts = async () => {
      const shot = await session.screenshot().catch(() => null);
      return [...session.takeLogArtifacts(), ...(shot ? [shot] : [])];
    };
    const shots = [];
    const failed = async (failure) => ({ failure, artifacts: [...shots, ...(await artifacts())] });

    for (const action of config.actions) {
      if (performance.now() - startedAt >= budget) {
        return failed({ outcome: "timeout", fields: { deadline: budget, last_state: lastState(action) } });
      }
      if (action.action === "screenshot") {
        shots.push(await session.screenshot());
        continue;
      }
      const failure = await performAction(session, page, action, { context, deadline: budget, timeout: left() });
      if (failure) return failed(failure);
    }

    const url = new URL(page.url() === "about:blank" ? context.target.base_url : page.url());
    const result = withPage({
      type: "browser",
      latency_ms: Math.round(performance.now() - startedAt),
      url: url.toString(),
      path: url.pathname,
      texts: await texts(page, step.extracts),
    }, session);
    return { result, artifacts: [...shots, ...(await artifacts())] };
  },

  // Values a later step can read: the final URL or the text of an element.
  extract(extract, result) {
    if (extract.source === "url") return { found: true, value: result.url };
    if (extract.source === "text") return { found: Object.hasOwn(result.texts, extract.path), value: result.texts[extract.path] };
    return null;
  },
};
