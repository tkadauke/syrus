module Monitors
  # Advertises the `browser` runtime on a worker that has the headless Chromium
  # the worker image ships, so runs with browser steps are routed only to
  # workers that can drive one (DOC-49 section 5). Probes run with an empty
  # environment, so the binary is named by absolute path.
  class BrowserProbe
    include Syrus::Plugin::WorkerCapabilityProbe

    BROWSER_PATH = "/opt/syrus-browser/chromium".freeze

    def self.capability_probes(env: ENV)
      [ { dimension: "runtime", token: "browser", command: [ env.fetch("MONITORS_BROWSER_PATH", BROWSER_PATH), "--version" ] } ]
    end
  end
end
