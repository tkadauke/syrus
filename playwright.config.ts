import { defineConfig } from "@playwright/test"
import { existsSync, readdirSync } from "node:fs"
import path from "node:path"

// Reuses the Chromium build the worker image already downloads for the
// SyrusBrowser MCP tool set (see Dockerfile's worker-deps stage and
// plugins/browser/app/services/syrus_browser/session.rb) instead of letting
// Playwright fetch its own copy at test time.
//
// That reuse is an optimisation for the image, not a requirement: both the path
// and the `chrome-linux64/chrome` layout under it are Linux-specific, so on a
// developer's machine there is nothing there. Pinning it unconditionally made
// every local run die with "Failed to launch chromium because executable
// doesn't exist at /opt/ms-playwright/...". When the pinned binary is absent we
// fall through to the browser Playwright manages itself.
const browsersPath = process.env.PLAYWRIGHT_BROWSERS_PATH ?? "/opt/ms-playwright"
const pinnedChromium = path.join(browsersPath, "chromium-1200", "chrome-linux64", "chrome")
const launchOptions = existsSync(pinnedChromium) ? { executablePath: pinnedChromium } : {}

// Core E2E specs live in e2e/; each plugin owns its own under
// plugins/<name>/e2e/. Selecting tests by a path argument is ambiguous here
// (every plugin's path contains "e2e/", so does core's), so each tree gets
// its own named Playwright project instead: `--project=core` or
// `--project=<plugin-name>` picks exactly one, no path collision possible.
// Omitting --project runs every project, i.e. core + all plugins.
const pluginsDir = path.join(__dirname, "plugins")
const pluginProjects = existsSync(pluginsDir)
  ? readdirSync(pluginsDir, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .filter((entry) => existsSync(path.join(pluginsDir, entry.name, "e2e")))
      .map((entry) => ({
        name: entry.name,
        testDir: path.join(pluginsDir, entry.name, "e2e"),
        // Sign-in and plugin activation can trigger several full page loads
        // before a plugin's own 60-second readiness check on a busy worker.
        timeout: 90_000
      }))
  : []

// A port of its own, not 3000. `reuseExistingServer` adopts whatever is already
// listening, and on a developer's machine 3000 is routinely taken by something
// that is not this suite's server -- `bin/dev`, or a Colima/Docker forward for
// the local Syrus stack, which answers /up convincingly. The suite would then
// run against that instance instead, and job-creation.spec.ts would create a
// real Job in someone else's database. Override with E2E_PORT if 3101 is taken.
const port = Number(process.env.E2E_PORT ?? 3101)
const baseURL = process.env.E2E_BASE_URL ?? `http://127.0.0.1:${port}`

export default defineConfig({
  timeout: 30_000,
  // Plugin routes load their frontend bundle and data on first visit. On a
  // busy grader worker that can legitimately take longer than Playwright's
  // five-second assertion default even though the request is healthy.
  expect: { timeout: 15_000 },
  // On GitHub Actions, report each failed test as a check annotation as well.
  // Without it a red e2e check said only "Process completed with exit code 1":
  // which tests failed was visible only in the raw job log, so neither an
  // operator glancing at the check nor a CI-repair agent reading annotations
  // could tell what broke.
  reporter: process.env.GITHUB_ACTIONS ? [["github"], ["list"]] : [["list"]],
  // One worker. Every spec signs in as the same seeded demo user and drives
  // the same Rails app, and several of them legitimately change that shared
  // world: settings-preferences switches the user's locale (the whole UI
  // renders in German for as long as it holds), job-lifecycle approves a
  // seeded Job, landing-queue pauses landing. Teardown puts each back, but
  // teardown cannot help a spec reading the same user in parallel -- it sees
  // German mid-test and fails looking for an English button.
  //
  // Slower and deterministic beats faster and arbitrary here; the suite has
  // its own path-scoped workflow rather than a slot in ci.yml's budget.
  workers: 1,
  // Skipped entirely when E2E_BASE_URL points the suite at an already-running
  // server, which is how CI targets a deployed instance.
  webServer: process.env.E2E_BASE_URL ? undefined : {
    command: `PORT=${port} bin/syrus-preview-dev`,
    url: `http://127.0.0.1:${port}/up`,
    // Reuse is a local convenience only. Under E2E_ISOLATE (graders) it is a
    // correctness hazard: the port is host-global, so a second run on the same
    // worker would silently adopt the first run's server and grade one
    // checkout's specs against another checkout's app -- a confident wrong
    // answer, which is worse than a port clash.
    reuseExistingServer: !process.env.CI && !process.env.E2E_ISOLATE,
    // Every spec signs in, from one address, and there are far more than the
    // ten attempts per three minutes the credential endpoints allow. Without
    // this the suite throttles itself: the first handful pass and the rest
    // fail waiting for the sign-in page to navigate (see AuthRateLimit).
    env: { SYRUS_DISABLE_AUTH_RATE_LIMIT: "1" },
    // bin/syrus-preview-dev builds the SPA and Tailwind before it starts Rails,
    // and a cold local boot of this app -- every plugin, development mode --
    // does not finish inside the two minutes that were enough for a warm image.
    timeout: 420_000
  },
  use: {
    baseURL,
    headless: true,
    launchOptions,
    // Recording is off by default and costs nothing when off. E2E_VIDEO=1
    // keeps a .webm per test under test-results/, which is the way to watch a
    // headless run after the fact -- `--headed` shows it live instead.
    //
    // Playwright's own tracing (`--trace on`) is the richer artifact, but it
    // hangs here under Node 26 the same way `playwright install` does: the
    // test times out with no action recorded. Use video until that is fixed.
    video: process.env.E2E_VIDEO ? "on" : "off"
  },
  projects: [
    { name: "core", testDir: "./e2e" },
    {
      name: "core-webkit-screenshot",
      testDir: "./e2e",
      testMatch: ["screenshot-capture-parity.spec.ts", "chat-header-layout.spec.ts", "goto-shortcuts.spec.ts", "goto-catalog.spec.ts"],
      // The app registers a service worker on every page load. Once it
      // controls the page, WebKit routes the page's requests through it and
      // page.route never sees them, so this project's stubbed review diff was
      // silently replaced by the seeded one. Nothing here tests the worker.
      use: { browserName: "webkit", launchOptions: {}, serviceWorkers: "block" }
    },
    // Firefox is optional on workers provisioned only for Chromium and WebKit.
    ...(process.env.E2E_FIREFOX === "1" ? [{
      name: "core-firefox-shortcuts",
      testDir: "./e2e",
      testMatch: ["goto-shortcuts.spec.ts", "goto-catalog.spec.ts"],
      use: { browserName: "firefox" as const, launchOptions: {} }
    }] : []),
    ...pluginProjects
  ]
})
