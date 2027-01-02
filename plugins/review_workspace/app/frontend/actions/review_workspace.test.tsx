import "@app/builtInPluginContributions"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { ActionClient } from "@app/actions/client"
import { actionHarness, scope } from "@app/actions/testing"
import type { JobDetailPayload } from "@app/api/jobs"
import { DEFAULT_REVIEW_DIFF_SETTINGS } from "@app/api/reviewDiffSettings"
import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { useLayoutEffect, useState } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { ControlledReview, QueueActions } from "../routes/ReviewControls"
import provider from "./review_workspace"

const version = { id: 100, job_id: 42, version_index: 1, base_sha: "base", head_sha: "head", metadata: {} }
const files = [
  { path: "one.txt", patch: "@@ -1,2 +1,4 @@\n+first\n context\n+second\n line" },
  { path: "two.txt", patch: "@@ -0,0 +1 @@\n+third" }
]
const comments = ["Ada", "Lin", "Ada"].map((name, index) => ({
  id: index + 1,
  job_id: 42,
  user_id: name === "Ada" ? 1 : 2,
  user: { display_name: name },
  diff_review_version_id: version.id,
  anchor_kind: "review",
  body: ["Outstanding", "Another reviewer", "Handled"][index],
  state: index === 2 ? "resolved" : "draft"
}))
const payload = { job: { id: 42 }, workflows: [], feedback_history: [], typed_artifacts: [] } as unknown as JobDetailPayload
const jobs = [42, 43, 44].map((id) => ({
  id,
  slug: "JOB-" + id,
  revision: 1,
  title: "Review",
  priority: "medium",
  ready_at: "",
  dependency_blocked: false,
  repository: { id: 1, slug: "example/repo" },
  pr_number: id,
  approval: { can_approve: true, path: null, unavailable_reason: null }
}))

afterEach(() => vi.restoreAllMocks())

async function setup(empty = false, rejectSave = false, delays: { patch?: Promise<void>; settings?: Promise<void> } = {}) {
  const query = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const scroll = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollIntoView")
  Object.defineProperty(HTMLElement.prototype, "scrollIntoView", { configurable: true, value: vi.fn() })
  onTestFinished(() => {
    if (scroll) Object.defineProperty(HTMLElement.prototype, "scrollIntoView", scroll)
    else Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
  })
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = new URL(String(input), location.origin).pathname
    if (path.endsWith("/source_diff"))
      return jsonResponse({
        job_id: 42,
        version,
        versions: [version],
        base_sha: "base",
        head_sha: "head",
        files: delays.patch ? [{ path: "one.txt", patch_bytes: 54 }] : empty ? [] : files
      })
    if (path.endsWith("/source_file_diff")) {
      await delays.patch
      return jsonResponse({ patch: files[0].patch })
    }
    if (path.endsWith("/review_diff_settings") && init?.method !== "PATCH") await delays.settings
    if (path.endsWith("/diff_review_versions")) return jsonResponse({ job_id: 42, versions: [version] })
    if (path.endsWith("/diff_review_comments")) return jsonResponse({ job_id: 42, comments: empty ? [] : comments })
    if (rejectSave && init?.method === "PATCH") return jsonResponse({}, 403)
    if (path.endsWith("/review_diff_settings"))
      return jsonResponse({ review_diff_settings: { ...DEFAULT_REVIEW_DIFF_SETTINGS, ...JSON.parse(String(init?.body ?? "{}")).review_diff_settings } })
    return jsonResponse({}, 404)
  })
  let client: ActionClient
  function Workspace() {
    const store = useActionContext()!
    useLayoutEffect(() => {
      client = new ActionClient(store)
      return () => client.dispose()
    }, [store])
    const [index, setIndex] = useState(0)
    return (
      <>
        <h1>{jobs[index].slug}</h1>
        <QueueActions
          active={jobs[index]}
          jobs={empty ? jobs.slice(0, 1) : jobs}
          enabled
          selectJob={(offset) => setIndex((index + offset + jobs.length) % jobs.length)}
        />
        {!index && <ControlledReview payload={payload} />}
      </>
    )
  }
  const tree = (enabled: boolean) => (
    <MemoryRouter initialEntries={["/review/JOB-42"]}>
      <ActionScope
        bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: enabled ? ["review_workspace"] : [] } }}
      >
        <QueryClientProvider client={query}>
          <Workspace />
        </QueryClientProvider>
      </ActionScope>
    </MemoryRouter>
  )
  const rendered = render(tree(true))
  const signal = new AbortController().signal
  const search = () => client.search("Review workspace", signal)
  const row = async (id: number) => (await search()).find((item) => item.inventory.includes(id))!
  await waitFor(async () => expect(await row(567)).toBeDefined())
  async function run(id: number) {
    const item = await row(id)
    if (!item) throw new Error("Missing action " + id)
    expect(item.disabled).toBeUndefined()
    const prepared = client.prepare(item)!
    await act(async () => {
      await prepared.execute()
    })
  }
  return { query, client: client!, search, row, run, signal, disable: () => rendered.rerender(tree(false)) }
}

it("discovers 565–573 only for the enabled owner and follows the pending queue both ways", async () => {
  const { search, run, row, client, disable } = await setup()
  expect((await search()).flatMap((item) => item.inventory)).toEqual([565, 566, 567, 568, 569, 570, 571, 572, 573])
  const stale = client.prepare(await row(571))!
  await run(565)
  expect(screen.getByRole("heading", { name: "JOB-43" })).toBeVisible()
  expect(await stale.execute()).toBeUndefined()
  await run(566)
  await screen.findByText("Outstanding")
  const prepared = client.prepare(await row(565))!
  disable()
  expect(await prepared.execute()).toBeUndefined()
  expect(await search()).toEqual([])
  expect(screen.queryByText("Review controls")).toBeNull()
})

it("567 cancels or applies a live reviewer choice and 568 narrows it to unresolved feedback", async () => {
  const { client, row, signal, run } = await setup()
  const picker = await row(567)
  const [ada] = await client.lookup(picker, "ada", signal)
  expect(client.prepare(picker, undefined, { ...ada })).toBeUndefined()
  const cancelled = client.prepare(picker, undefined, ada)!
  await client.lookup(picker, "lin", signal)
  expect(await cancelled.execute()).toBeUndefined()
  expect(screen.getByText("Another reviewer")).toBeVisible()
  const [valid] = await client.lookup(picker, "ada", signal)
  await act(async () => {
    await client.prepare(picker, undefined, valid)!.execute()
  })
  expect(screen.queryByText("Another reviewer")).toBeNull()
  expect(screen.getByText("Handled")).toBeVisible()
  await run(568)
  expect(screen.queryByText("Handled")).toBeNull()
  expect(screen.getByText("Outstanding")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: /Clear filters/ }))
  expect(screen.getByText("Another reviewer")).toBeVisible()
})

it("569–573 update the actual layout, disclosures and change focus across hunks and files", async () => {
  const { run } = await setup()
  await run(569)
  await waitFor(() => expect(document.querySelector('[data-review-diff-view="split"]')).toBeTruthy())
  await run(571)
  expect(document.querySelector("[data-diff-kind=add]")).toBeNull()
  await run(570)
  expect(document.querySelectorAll("[data-diff-kind=add]")).toHaveLength(3)
  for (const [id, text] of [
    [572, "first"],
    [572, "second"],
    [572, "third"],
    [573, "second"]
  ] as const) {
    await run(id)
    expect(document.activeElement).toHaveTextContent(text)
  }
})

it("explains unavailable operations for a single review with empty evidence", async () => {
  const { search, client } = await setup(true)
  for (const item of await search()) {
    expect(item.disabled).toBeTruthy()
    expect(client.prepare(item)).toBeUndefined()
  }
})

it("withholds controls for an unmounted or fabricated review identity", async () => {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  harness.context.update({ ...scope, plugins: [...scope.plugins, "review_workspace"] })
  harness.context.publish({ current: { type: "review_workspace", id: "42", revision: "unknown" } })
  expect(await harness.search("Review workspace")).toEqual([])
})

it("rejects a prepared reviewer after a refresh removes them and a pending collapse after the UI changes", async () => {
  const { client, row, signal, query } = await setup()
  const picker = await row(567)
  const [ada] = await client.lookup(picker, "ada", signal)
  const prepared = client.prepare(picker, undefined, ada)!
  act(() => {
    query.setQueriesData({ queryKey: ["jobs", "42", "diff_review_comments"] }, { job_id: 42, comments: [comments[1]] })
  })
  await waitFor(() => expect(screen.queryByText("Outstanding")).toBeNull())
  expect(await prepared.execute()).toBeUndefined()
  expect(screen.getByText("Another reviewer")).toBeVisible()
  fireEvent.click(screen.getByText("Review controls"))
  const collapse = client.prepare(await row(571))!
  fireEvent.click(screen.getByRole("button", { name: "Collapse all files" }))
  expect(screen.getByRole("button", { name: "Expand all files" })).toBeEnabled()
  fireEvent.click(screen.getByRole("button", { name: "Expand all files" }))
  expect(await collapse.execute()).toBeUndefined()
  expect(document.querySelector("[data-diff-kind=add]")).toBeTruthy()
})

it("rolls back 569 and shows the save error on denial", async () => {
  const { run } = await setup(false, true)
  await run(569)
  expect(await screen.findByText("Could not save review settings.")).toBeVisible()
  expect(document.querySelector('[data-review-diff-view="unified"]')).toBeTruthy()
})

function delayResponse() {
  let release!: () => void
  const pending = new Promise<void>((resolve) => {
    release = resolve
  })
  return { pending, release }
}

it.each([
  [572, "first"],
  [573, "second"]
] as const)("%i waits for a delayed text patch and focuses %s", async (id, expected) => {
  const patch = delayResponse()
  const { run } = await setup(false, false, { patch: patch.pending })
  await run(id)
  expect(document.activeElement).not.toHaveAttribute("data-diff-file")
  patch.release()
  await waitFor(() => expect(document.activeElement).toHaveAttribute("data-diff-kind", "add"))
  expect(document.activeElement).toHaveTextContent(expected)
})

it("569 waits for saved settings and restores them after a denied save", async () => {
  const settings = delayResponse()
  const { row, run } = await setup(false, true, { settings: settings.pending })
  fireEvent.click(screen.getByText("Review controls"))
  const toggle = screen.getByRole("button", { name: "Toggle split diff" })
  expect(toggle).toBeDisabled()
  expect((await row(569)).disabled).toBeTruthy()
  settings.release()
  await waitFor(() => expect(toggle).toBeEnabled())
  await run(569)
  expect(await screen.findByText("Could not save review settings.")).toBeVisible()
  expect(document.querySelector('[data-review-diff-view="unified"]')).toBeTruthy()
})

it("565 and 566 work from the workspace without the palette and disappear when disabled", async () => {
  const { disable } = await setup()
  fireEvent.click(screen.getByRole("button", { name: "Previous pending review" }))
  expect(screen.getByRole("heading", { name: "JOB-44" })).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Next pending review" }))
  expect(screen.getByRole("heading", { name: "JOB-42" })).toBeVisible()
  disable()
  expect(screen.queryByRole("button", { name: "Next pending review" })).toBeNull()
})

it("explains the single review and narrow screen blocks without hover", async () => {
  vi.stubGlobal("matchMedia", (query: string) => ({ matches: query.includes("max-width"), addEventListener: vi.fn(), removeEventListener: vi.fn() }))
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  await setup(true)
  expect(screen.getByText("No other pending reviews")).toBeVisible()
  fireEvent.click(screen.getByText("Review controls"))
  expect(screen.getByText("Split diff requires a wider screen")).toBeVisible()
})

it("cancels a pending reveal when a different revision replaces the same file", async () => {
  const patch = delayResponse()
  const { query, run } = await setup(false, false, { patch: patch.pending })
  await run(572)
  act(() => {
    query.setQueryData(["jobs", "42", "review_source_diff"], {
      job_id: 42,
      version,
      versions: [version],
      base_sha: "base",
      head_sha: "updated",
      files: [{ path: "one.txt", patch: "@@ -0,0 +1 @@\n+replacement" }]
    })
  })
  await screen.findByText("replacement")
  await act(async () => patch.release())
  expect(document.activeElement?.closest("[data-diff-file]")).toBeNull()
})
