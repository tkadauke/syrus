import { test, expect, type Page } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"
import { waitForPluginEnabled } from "../../../e2e/support/plugins"
import { expectNativePluginSurface } from "../../../e2e/support/pluginNativeUi"

// The post-enable assertion below asks for 60s, which the default 30s *test*
// budget made unreachable -- the test died at 30s whatever the assertion said.
test.slow()

const GENERATED_AT = "2026-01-01T00:00:00Z"

const KUBECONFIG = `apiVersion: v1
kind: Config
current-context: e2e
contexts:
  - name: e2e
    context:
      cluster: e2e-cluster
      user: e2e-user
clusters:
  - name: e2e-cluster
    cluster:
      server: https://k8s.e2e.example.internal:6443
users:
  - name: e2e-user
    user:
      token: fake-e2e-token
`

const RESOURCE_PATH = /\/api\/v1\/app\/admin\/kubernetes_clusters\/\d+\/(namespaces|pods|nodes|overview|pods\/[^/]+\/logs)$/

const DESCRIBE_ENVELOPES: Record<string, { envelope: string; kind: string }> = {
  "/namespaces": { envelope: "namespace", kind: "Namespace" },
  "/nodes": { envelope: "node", kind: "Node" },
  "/pods": { envelope: "pod", kind: "Pod" },
  "/deployments": { envelope: "deployment", kind: "Deployment" },
  "/statefulsets": { envelope: "stateful_set", kind: "StatefulSet" },
  "/daemonsets": { envelope: "daemon_set", kind: "DaemonSet" },
  "/jobs": { envelope: "job", kind: "Job" },
  "/cronjobs": { envelope: "cron_job", kind: "CronJob" },
  "/services": { envelope: "service", kind: "Service" },
  "/ingresses": { envelope: "ingress", kind: "Ingress" },
  "/configmaps": { envelope: "config_map", kind: "ConfigMap" },
  "/secrets": { envelope: "secret", kind: "Secret" },
  "/pvcs": { envelope: "persistent_volume_claim", kind: "PersistentVolumeClaim" }
}

// There is no reachable external Kubernetes API server in the preview
// sandbox, so route interception stands in for one -- creating/editing a
// cluster only ever parses the pasted kubeconfig locally (no live
// connection attempt), but browsing a cluster's namespaces/pods/nodes hits
// the real backend, which in turn would try to reach the (fake) cluster
// API server. Intercepting those resource endpoints lets this spec exercise
// the real "register cluster -> browse -> view read-only resources" path.
async function mockClusterResources(page: Page) {
  await page.route((url) => RESOURCE_PATH.test(url.pathname), async (route) => {
    const requestUrl = new URL(route.request().url())
    const path = requestUrl.pathname

    // A `name` query param switches the shared route from list to describe.
    const describeName = requestUrl.searchParams.get("name")
    if (describeName) {
      const suffix = Object.keys(DESCRIBE_ENVELOPES).find((candidate) => path.endsWith(candidate))
      if (suffix) {
        const { envelope, kind } = DESCRIBE_ENVELOPES[suffix]
        await route.fulfill({
          json: {
            available: true,
            generated_at: GENERATED_AT,
            [envelope]: { apiVersion: "v1", kind, metadata: { name: describeName, namespace: requestUrl.searchParams.get("namespace") } }
          }
        })
        return
      }
    }

    if (path.endsWith("/namespaces")) {
      await route.fulfill({
        json: {
          available: true,
          generated_at: GENERATED_AT,
          truncated: false,
          namespaces: [
            { name: "default", status: "Active", created_at: GENERATED_AT },
            { name: "kube-system", status: "Active", created_at: GENERATED_AT }
          ]
        }
      })
      return
    }

    if (path.endsWith("/nodes")) {
      await route.fulfill({
        json: {
          available: true,
          generated_at: GENERATED_AT,
          truncated: false,
          nodes: [
            {
              name: "node-1",
              ready: true,
              roles: [ "control-plane" ],
              kubelet_version: "v1.29.0",
              internal_ip: "10.0.0.1",
              capacity_cpu: "4",
              capacity_memory: "16Gi",
              allocatable_cpu: "3800m",
              allocatable_memory: "15Gi",
              created_at: GENERATED_AT
            }
          ]
        }
      })
      return
    }

    if (path.endsWith("/overview")) {
      await route.fulfill({
        json: {
          generated_at: GENERATED_AT,
          nodes: { available: false, reason: "metrics_unavailable", message: "metrics-server not installed" },
          pods: { available: false, reason: "metrics_unavailable", message: "metrics-server not installed" }
        }
      })
      return
    }

    if (path.endsWith("/pods")) {
      await route.fulfill({
        json: {
          available: true,
          generated_at: GENERATED_AT,
          truncated: true,
          pods: [
            {
              name: "web-6f8d9c-abc12",
              namespace: "default",
              status: "Running",
              pod_ip: "10.0.0.5",
              node_name: "node-1",
              ready: "1/1",
              restart_count: 0,
              container_names: [ "web" ],
              created_at: GENERATED_AT
            }
          ]
        }
      })
      return
    }

    if (/\/pods\/[^/]+\/logs$/.test(path)) {
      await route.fulfill({
        json: {
          available: true,
          generated_at: GENERATED_AT,
          pod: "web-6f8d9c-abc12",
          namespace: "default",
          container: "web",
          log: "starting server\nlistening on :8080\n"
        }
      })
      return
    }

    await route.continue()
  })
}

const WRITE_ACTION_BUTTON = /scale|restart rollout|cordon|delete pod|uncordon/i

test("K8s Cluster Viewer registers a cluster and browses it read-only, with no write-action controls", async ({ page }) => {
  const clusterLabel = `Home lab ${Date.now()}`

  await signInAsDemo(page)
  await mockClusterResources(page)

  await page.goto("/admin/plugins")
  // By heading, not by any text in the card: a plugin's card lists the
  // plugins that depend on it ("Required by: tailscale, git_mirror"), so a
  // loose text match now resolves to two cards.
  const pluginCard = page.getByRole("region", { name: "Registered plugins" })
    .getByRole("article")
    .filter({ has: page.getByRole("heading", { name: "Kubernetes Cluster Viewer", exact: true }) })
  await expect(pluginCard).toBeVisible()
  const enableButton = pluginCard.getByRole("button", { name: "Enable" })
  if (await enableButton.isVisible()) {
    await enableButton.click()
    // Enabling navigates to the plugin's own page (/admin/plugins/<name>); it
    // does not reload the list. So the card locator above cannot resolve any
    // more -- assert on the page we actually land on. `pluginCard` is not used
    // past this block.
    await waitForPluginEnabled(page, "k8s_cluster")
  }

  await page.goto("/k8s_clusters")
  await expect(page.getByRole("heading", { name: "Kubernetes Clusters" })).toBeVisible()
  await expectNativePluginSurface(page, "Kubernetes Clusters")

  // Registration lives in a dialog now, not inline on the page: "Add cluster"
  // is the trigger that opens it, and the dialog carries a second button with
  // the same name to submit. Click the trigger while it is still the only one,
  // then scope the fields and the submit to the dialog so the duplicate name
  // cannot go ambiguous.
  await page.getByRole("button", { name: "Add cluster", exact: true }).click()
  const addClusterDialog = page.getByRole("dialog")
  await addClusterDialog.getByLabel("Label", { exact: true }).fill(clusterLabel)
  await addClusterDialog.getByLabel("Kubeconfig", { exact: true }).fill(KUBECONFIG)
  await addClusterDialog.getByRole("button", { name: "Add cluster", exact: true }).click()

  const clusterRow = page.getByRole("row", { name: new RegExp(clusterLabel) })
  await expect(clusterRow).toBeVisible()
  await expect(clusterRow.getByText("Read-only")).toBeVisible()
  await expect(clusterRow.getByText("Bearer token")).toBeVisible()

  await test.step("the cluster list can grow and scroll vertically", async () => {
    const main = page.getByRole("main", { name: "Kubernetes Cluster Viewer" })
    await expect(main).toHaveCSS("overflow-y", "visible")
    await expect.poll(() => main.evaluate((element) => element.scrollHeight <= element.clientHeight)).toBe(true)
  })

  // Read-only-by-default posture: no scale/restart/cordon controls exist in
  // the admin cluster list, before a cluster is even browsed.
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)

  await clusterRow.getByRole("button", { name: "Browse" }).click()
  await expect(page.getByRole("heading", { name: `Browsing ${clusterLabel}` })).toBeVisible()

  // Overview tab (the default view) shows node count and metrics read-only.
  await expect(page.getByText("1/1 ready")).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)

  await test.step("mobile headings and controls have one inset around a flush overview", async () => {
    const desktop = page.viewportSize()!
    await page.setViewportSize({ width: 375, height: 812 })
    const main = page.getByRole("main", { name: "Kubernetes Cluster Viewer" })
    const title = main.getByRole("heading", { name: `Browsing ${clusterLabel}` })
    const usage = main.getByRole("heading", { name: "Resource usage" })
    const picker = main.getByRole("button", { name: "Cluster view" })
    const back = main.getByRole("button", { name: "Back to clusters" })
    await expect(usage).toBeVisible()
    const bounds = (await main.boundingBox())!
    const inset = await main.evaluate(() => parseFloat(getComputedStyle(document.documentElement).fontSize))
    expect((await title.boundingBox())!.x - bounds.x).toBeCloseTo(inset, 0)
    expect((await picker.boundingBox())!.x - bounds.x).toBeCloseTo(inset, 0)
    const right = (await back.boundingBox())!
    expect(bounds.x + bounds.width - right.x - right.width).toBeCloseTo(inset, 0)
    expect((await usage.boundingBox())!.x).toBeCloseTo(bounds.x, 0)
    await expect(usage).toHaveCSS("padding-left", `${inset}px`)
    await page.setViewportSize(desktop)
  })

  // Namespaces listed on the overview tab open the read-only detail drawer.
  // The namespace name is a button inside the cell, so clicking the cell itself
  // never fires its handler. Click the button, as ClusterBrowser's own component
  // test does.
  await page.getByRole("button", { name: "default", exact: true }).click()
  await expect(page.getByRole("dialog", { name: "Namespaces default" })).toBeVisible()
  await expect(page.getByText("kind: Namespace")).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)
  await page.getByRole("button", { name: "Close details" }).click()
  await expect(page.getByRole("dialog")).toHaveCount(0)

  await page.getByRole("button", { name: "Cluster view" }).click()
  await page.getByRole("option", { name: "Workloads" }).click()
  await expect(page.getByRole("cell", { name: "web-6f8d9c-abc12" })).toBeVisible()
  await expect(page.getByRole("cell", { name: "Running" })).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)

  // Per-pod metrics columns render even when metrics-server is absent (dashes).
  await expect(page.getByRole("columnheader", { name: "CPU" })).toBeVisible()
  await expect(page.getByRole("columnheader", { name: "Memory" })).toBeVisible()

  // Client-side table search narrows the rows without a new request.
  await page.getByLabel("Filter rows").fill("zzz-no-such-pod")
  await expect(page.getByText("No rows match the current filter.")).toBeVisible()
  await expect(page.getByRole("cell", { name: "web-6f8d9c-abc12" })).toHaveCount(0)
  await page.getByLabel("Filter rows").fill("")
  await expect(page.getByRole("cell", { name: "web-6f8d9c-abc12" })).toBeVisible()

  // The API's truncated flag renders as a visible capped-results notice.
  await expect(page.getByText("Showing partial results — the server capped this list.")).toBeVisible()

  // Clicking a workload row opens the same drawer with the full object YAML.
  await page.getByRole("cell", { name: "web-6f8d9c-abc12" }).click()
  await expect(page.getByRole("dialog", { name: "Pods default/web-6f8d9c-abc12" })).toBeVisible()
  await expect(page.getByText("kind: Pod")).toBeVisible()
  await expect(page.getByText("Read-only — values cannot be edited here.")).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)
  await page.getByRole("button", { name: "Close details" }).click()
  await expect(page.getByRole("dialog")).toHaveCount(0)

  const namespacePicker = page.getByRole("button", { name: "Namespace", exact: true, expanded: false })
  await expect(namespacePicker).toBeVisible()
  await test.step("the namespace toolbar fits a narrow phone in one row", async () => {
    const desktop = page.viewportSize()!
    const view = page.getByRole("button", { name: "Cluster view" })
    const back = page.getByRole("button", { name: "Back to clusters" })
    const backWidth = (await back.boundingBox())!.width
    await page.setViewportSize({ width: 320, height: 700 })
    const left = (await view.boundingBox())!
    const middle = (await namespacePicker.boundingBox())!
    const right = (await back.boundingBox())!
    expect(left.x).toBeGreaterThan(0)
    expect(left.width).toBeGreaterThan(0)
    expect(left.x + left.width).toBeLessThanOrEqual(middle.x)
    expect(middle.width).toBeGreaterThan(0)
    expect(middle.x + middle.width).toBeLessThanOrEqual(right.x)
    expect(right.width).toBeCloseTo(backWidth, 0)
    expect(right.x + right.width).toBeLessThan(320)
    for (const control of [left, middle]) {
      expect(control.y + control.height / 2).toBeCloseTo(right.y + right.height / 2, 0)
    }
    await page.setViewportSize(desktop)
  })
  await namespacePicker.click()
  await expect(page.getByRole("option", { name: "default" })).toBeVisible()
  await expect(page.getByRole("option", { name: "kube-system" })).toBeVisible()

  // Logs tab: pick a pod, tune the read-only tail options, and search the output.
  await page.getByRole("button", { name: "Cluster view" }).click()
  await page.getByRole("option", { name: "Logs", exact: true }).click()
  await expect(page.getByText("Select a pod to view its log tail.")).toBeVisible()
  await page.getByRole("button", { name: "Pod" }).click()
  await page.getByRole("option", { name: "default/web-6f8d9c-abc12" }).click()
  await expect(page.getByText("starting server")).toBeVisible()
  // Single-container pod: no container picker, but tail-size and log options render.
  await expect(page.getByRole("button", { name: "Container" })).toHaveCount(0)
  await expect(page.getByRole("button", { name: "Lines" })).toBeVisible()
  await expect(page.getByLabel("Previous container")).toBeVisible()
  await expect(page.getByLabel("Show timestamps")).toBeVisible()
  await expect(page.getByLabel("Follow")).toBeVisible()
  await expect(page.getByRole("button", { name: "Refresh" })).toBeVisible()
  await page.getByLabel("Previous container").check()
  await page.getByLabel("Show timestamps").check()
  await expect(page.getByText("starting server")).toBeVisible()
  await page.getByLabel("Search logs").fill("zzz-no-such-line")
  await expect(page.getByText("No log lines match the current search.")).toBeVisible()
  await page.getByLabel("Search logs").fill("listening")
  await expect(page.getByText("listening on :8080")).toBeVisible()
  await expect(page.getByText("starting server")).toHaveCount(0)
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)

  await page.getByRole("button", { name: "Cluster view" }).click()
  await page.getByRole("option", { name: "Nodes", exact: true }).click()
  await expect(page.getByRole("cell", { name: "node-1" })).toBeVisible()
  await expect(page.getByRole("cell", { name: "control-plane" })).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)

  await page.getByRole("cell", { name: "node-1" }).click()
  await expect(page.getByRole("dialog", { name: "Nodes node-1" })).toBeVisible()
  await expect(page.getByText("kind: Node")).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)
  await page.getByRole("button", { name: "Close details" }).click()
  await expect(page.getByRole("dialog")).toHaveCount(0)

  // Enabling "Allow write actions" on the cluster does not unlock any write
  // controls in this read-only admin UI -- allow_writes only gates the
  // separate agentic MCP tool set, never the web browser.
  await page.getByRole("button", { name: "Back to clusters" }).click()
  await clusterRow.getByRole("button", { name: "Edit" }).click()
  // Editing opens a dialog, same as registration above -- the fields are not
  // inline in the row any more.
  const editClusterDialog = page.getByRole("dialog")
  await editClusterDialog.getByLabel("Allow write actions").check()
  await editClusterDialog.getByRole("button", { name: "Save", exact: true }).click()
  await expect(clusterRow.getByText("Read-write")).toBeVisible()

  await clusterRow.getByRole("button", { name: "Browse" }).click()
  await expect(page.getByRole("heading", { name: `Browsing ${clusterLabel}` })).toBeVisible()
  await expect(page.getByRole("button", { name: WRITE_ACTION_BUTTON })).toHaveCount(0)
})
