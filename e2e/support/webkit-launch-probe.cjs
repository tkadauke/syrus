// Launches WebKit once and closes it. bin/test-e2e runs this before the suite
// to learn whether the core-webkit-screenshot project can run on this host.
//
// The WebKit binary alone is not enough: it also needs host libraries
// (GStreamer, GTK 4, libsecret, ...) that `playwright install` does not
// provide. GitHub CI installs them with `playwright install-deps`; the worker
// image installs only Chromium's, so on a grader every WebKit test failed in a
// few milliseconds at browserType.launch, before testing anything.
//
// Exit 0 when WebKit launches. Otherwise exit 1 and print a one-line reason.
const { webkit } = require("playwright-core")

function reasonFrom(error) {
  const lines = String((error && error.message) || error)
    .split("\n")
    .map((line) => line.replace(/[║╔╗╚╝═]/g, "").trim())
    .filter(Boolean)
  const missing = lines.find((line) => /missing dependencies/i.test(line))
  return missing || lines[0] || "WebKit failed to launch"
}

webkit
  .launch({ timeout: 60_000 })
  .then((browser) => browser.close())
  .then(
    () => process.exit(0),
    (error) => {
      process.stdout.write(reasonFrom(error))
      process.exit(1)
    }
  )
