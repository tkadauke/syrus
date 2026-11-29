import { test } from "@playwright/test"

// bin/test-e2e probes whether WebKit can launch on this host (see
// e2e/support/webkit-launch-probe.cjs) and sets E2E_WEBKIT_UNAVAILABLE to the
// reason when it cannot. Call at the top level of a spec file that a WebKit
// project runs, so its WebKit tests skip with that reason instead of failing
// at browserType.launch. The condition reads only `browserName`, an option,
// so a skipped test never launches the browser it would fail to launch.
export function skipWebKitWhenItCannotLaunch() {
  const reason = process.env.E2E_WEBKIT_UNAVAILABLE
  test.skip(({ browserName }) => browserName === "webkit" && Boolean(reason), `WebKit cannot launch on this host: ${reason ?? ""}`)
}
