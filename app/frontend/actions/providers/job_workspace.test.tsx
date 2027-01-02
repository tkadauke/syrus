import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { useLayoutEffect, type ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, expect, it, onTestFinished, vi } from "vitest"
import type { PreviewEnvironmentRecord } from "../../api/jobs"
import { ActionScope, useActionContext } from "../ActionScope"
import { actionHarness } from "../testing"
import { jsonResponse } from "../../testSupport"
import { stubVirtualizerMeasurementsForTest } from "../../test/virtualizerMeasurements"
import { SourceTab } from "../../routes/jobDetail/SourceBrowser"
import { jobSourceDiffPayload, jobSourcePayload } from "../../test/app/jobPayloads"
import { useSourceActions } from "../../routes/jobDetail/sourceActions"
import { useDiffReviewFeedback } from "../../routes/jobDetail/DiffReviewFeedback"
import { WarningActions } from "../../routes/jobDetail/WarningActions"
import { useJobCommand } from "../../routes/jobDetail/command"
import { PreviewPanel } from "../../components/PreviewPanel"
import { inventory } from "../../routes/jobDetail/jobActions"

const writeText = vi.fn()
const calls: { path: string; method: string; body: Record<string, unknown> }[] = []
const keys = Object.values(inventory).flatMap((group) => Object.keys(group))
const preview: PreviewEnvironmentRecord = {
  id: 91,
  state: "running",
  url: "https://demo.example.com/app",
  expires_at: null,
  error_message: null,
  error_reason: null
}
const warning = { id: "15", label: "Review failed", type: "warning", revision: "v3" }
const source = jobSourcePayload({ withFile: true })
const draft = {
  id: 5,
  updated_at: "v1",
  user_id: 1,
  job_id: 42,
  path: "file.rb",
  side: "left",
  anchor_key: "left:3:",
  old_line: 3,
  diff_review_version_id: 9,
  body: "Draft",
  state: "draft"
}
let visible = keys
let running = true
beforeEach(() => {
  visible = keys
  running = true
  preview.state = "running"
  calls.length = 0
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } })
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = String(input)
    if (path.endsWith("/discover")) return jsonResponse({ failed: false, rows: visible.map((key) => ({ key })) })
    if (path.endsWith("/lookup")) return jsonResponse({ failed: false, rows: [warning] })
    const method = init?.method ?? "GET"
    const body = init?.body instanceof FormData ? Object.fromEntries(init.body) : JSON.parse(String(init?.body || "{}"))
    calls.push({ path, method, body })
    if (path.includes("/source_diff")) {
      const diff = jobSourceDiffPayload({ baseRef: "before", headRef: "after" })
      diff.files[0].patch = "@@ -1,2 +1 @@\n-old\n-removed\n+new"
      return jsonResponse({ ...diff, base_sha: "before", head_sha: "after" })
    }
    if (path.includes("/source")) return jsonResponse(source)
    if (path.includes("/diff_review_versions")) return jsonResponse({ versions: [] })
    if (path.includes("diff_review_comments"))
      return jsonResponse({ comments: [draft, { ...draft, id: 6, anchor_key: "right::3", side: "right" }, { ...draft, id: 7, path: "other.rb" }] })
    if (path.includes("/logs")) return jsonResponse({ logs: [] })
    return jsonResponse({ preview: running || method === "POST" ? preview : null, deploy: null, redirect_to: "#done" })
  })
})
afterEach(() => {
  vi.restoreAllMocks()
  Reflect.deleteProperty(navigator, "clipboard")
  writeText.mockReset()
})

function mount(children: ReactNode) {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const query = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  function Bridge() {
    const store = useActionContext()!
    useLayoutEffect(() => {
      let release: undefined | (() => void)
      function sync() {
        release?.()
        release = harness.context.publish({ focus: store.snapshot().focus })
      }
      sync()
      const stop = store.subscribe(sync)
      return () => {
        stop()
        release?.()
      }
    }, [store])
    return null
  }
  const tree = (content: ReactNode) => (
    <MemoryRouter>
      <QueryClientProvider client={query}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: {} }}>
          <Bridge />
          {content}
        </ActionScope>
      </QueryClientProvider>
    </MemoryRouter>
  )
  const view = render(tree(children))
  async function row(id: number) {
    const result = (await harness.search()).find((item) => item.inventory.includes(id))
    expect(result, "missing command " + id).toBeDefined()
    return result!
  }
  async function run(id: number, input?: unknown, confirmed = false) {
    const command = await row(id)
    const choice = command.target === "explicit" ? (await harness.client.lookup(command, "", harness.signal))[0] : undefined
    const prepared = harness.client.prepare(command, input, choice)!
    await act(async () => {
      await prepared.execute(confirmed)
    })
  }
  return {
    ...harness,
    row,
    run,
    ids: async () => (await harness.search()).flatMap((r) => r.inventory).sort(),
    replace: (content: ReactNode) => view.rerender(tree(content))
  }
}

const compare = vi.fn()
function Source({ sha = "head" }: { sha?: string }) {
  const props = useSourceActions({ ...source, resolved_sha: sha }, compare)
  return (
    <div {...props}>
      <code>{source.file!.content}</code>
    </div>
  )
}
function selectSource() {
  const code = screen.getByText(/class User/)
  const range = document.createRange()
  range.setStart(code.firstChild!, 6)
  range.setEnd(code.firstChild!, 10)
  window.getSelection()!.removeAllRanges()
  window.getSelection()!.addRange(range)
  fireEvent.mouseUp(code)
}
it("183–189 scope source operations to the captured range and revision", async () => {
  const { ids, run, row, client, replace } = mount(<Source />)
  expect(await ids()).not.toContain(184)
  selectSource()
  expect(await ids()).toEqual([183, 184, 185, 186, 187, 188, 189])
  await run(183)
  expect(writeText).toHaveBeenLastCalledWith(source.file!.path)
  await run(184)
  expect(writeText).toHaveBeenLastCalledWith("User")
  await run(185)
  expect(writeText).toHaveBeenLastCalledWith(expect.stringContaining("\nUser\n"))
  const link = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  await run(188)
  expect(link.mock.instances[0]).toMatchObject({ download: "user.rb", pathname: "/api/v1/app/jobs/42/source_image" })
  await run(189)
  expect(compare).toHaveBeenCalledWith(source.merge_base_sha, "head", source.file!.path)
  const stale = client.prepare(await row(184))!
  replace(<Source sha="next" />)
  expect(await stale.execute()).toBeUndefined()
  expect(await ids()).not.toContain(184)
})
it("186–187 send only the selected text to the Job discussion and source repository", async () => {
  const { run, ids } = mount(<Source />)
  selectSource()
  await run(186, "Why?")
  await run(187, "Improve it")
  expect(calls).toContainEqual(
    expect.objectContaining({ path: "/api/v1/app/jobs/42/start_chat", body: { draft_note: "Why?", message_context: expect.stringContaining("User") } })
  )
  expect(calls.some((c) => c.body.repository_id === "3" && String(c.body.prompt).includes("User") && !String(c.body.prompt).includes("class User"))).toBe(true)
  visible = ["copyPath"]
  expect(await ids()).not.toContain(186)
})
function Diff() {
  const feedback = useDiffReviewFeedback({
    jobId: 42,
    enabled: true,
    diffReviewVersionId: 9,
    selectedPath: "file.rb",
    baseSha: "before",
    headSha: "after",
    surface: "job_review"
  })
  return (
    <button
      disabled={!feedback.commentsQuery.isSuccess}
      onClick={() =>
        feedback.onCommentLine!({
          file: { path: "file.rb" },
          line: { oldLine: 3, newLine: null, kind: "delete", code: "old", marker: "-", hunkId: 0 },
          side: "old"
        })
      }
    >
      Line
    </button>
  )
}
it("173–182 operate on one side of one version and require confirmation for deletion and submission", async () => {
  const { ids, run, row, client } = mount(<Diff />)
  await waitFor(() => expect(screen.getByText("Line")).toBeEnabled())
  fireEvent.click(screen.getByText("Line"))
  expect(await ids()).toEqual([173, 174, 175, 176, 177, 178, 179, 180, 181, 182])
  await run(175)
  await run(178, "Note")
  expect(calls.some((c) => c.method !== "GET")).toBe(false)
  await run(180)
  const url = new URL(writeText.mock.lastCall![0])
  expect(Object.fromEntries(url.searchParams)).toMatchObject({ diff_path: "file.rb", diff_base: "before", diff_head: "after", diff_anchor: "left:3:" })
  const link = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  await run(179)
  expect(link.mock.instances[0]).toMatchObject({ pathname: "/api/v1/app/jobs/42/source_file_diff_download" })
  const edit = await row(174)
  expect(() => client.prepare(edit, " ")).toThrow()
  await run(173, "Check")
  await run(174, "Edited")
  await run(176)
  await run(177, "Reply")
  await run(178, undefined, true)
  await run(181, "Why?")
  await run(182, "Fix it")
  await run(175, undefined, true)
  const writes = calls.filter((c) => c.method !== "GET")
  expect(writes.map((c) => c.path)).toEqual(expect.arrayContaining([expect.stringContaining("/5/resolve"), expect.stringContaining("/5/reply")]))
  expect(writes.some((c) => c.method === "DELETE" && c.path.endsWith("/5?diff_review_version_id=9&action_revision=v1"))).toBe(true)
  expect(writes.some((c) => c.method === "PATCH" && c.path.includes("/5?"))).toBe(true)
  expect(writes.map((c) => c.body)).toContainEqual({ comment_ids: [5], diff_review_version_id: 9, action_revisions: { "5": "v1" } })
  expect(writes.map((c) => c.body.diff_review_comment)).toContainEqual(expect.objectContaining({ body: "Check", path: "file.rb", side: "left", old_line: 3 }))
  expect(writes.some((c) => String(c.body.message_context).includes("Revision: before"))).toBe(true)
  expect(JSON.stringify(writes)).toContain("Fix it")
})

function Delivery() {
  return (
    <PreviewPanel
      queryKeyPrefix="job"
      entityId={42}
      repositoryId={3}
      queryKey={["jobs", "42"]}
      previewPath="/preview"
      previewLogsPath="/logs"
      deployPath="/deploy"
      canStart
      canDeploy
      initialPreview={running ? preview : null}
      initialPreviewProjects={[{ id: "web", label: "Web", path: ".", owner_config_path: null }]}
    />
  )
}
it("190 starts only the selected project after confirmation", async () => {
  running = false
  const { run } = mount(<Delivery />)
  await run(190)
  expect(calls.some((c) => c.method === "POST")).toBe(false)
  await run(190, undefined, true)
  expect(calls).toContainEqual({ path: "/preview", method: "POST", body: { project_id: "web" } })
})
it.each(["starting", "seeding"] as const)("191 confirms the exact %s preview without offering its URL", async (state) => {
  preview.state = state
  const { run, ids } = mount(<Delivery />)
  expect(await ids()).not.toContain(192)
  await run(191)
  expect(calls.some((call) => call.method === "DELETE")).toBe(false)
  await run(191, undefined, true)
  expect(calls).toContainEqual(expect.objectContaining({ method: "DELETE", path: "/preview?preview_id=91" }))
})

it("hides stop and copy while the preview is stopping", async () => {
  preview.state = "stopping"
  const { ids } = mount(<Delivery />)
  const available = await ids()
  expect(available).not.toContain(191)
  expect(available).not.toContain(192)
})

it("191–194 scope logs and stop to the active environment and leave deployment to the operator", async () => {
  const { run, ids } = mount(<Delivery />)
  expect(await ids()).toEqual([191, 192, 193, 194])
  await run(192)
  expect(writeText).toHaveBeenCalledWith(preview.url)
  await run(193)
  expect(await screen.findByRole("dialog")).toBeInTheDocument()
  expect(calls.some((c) => c.path === "/logs?preview_id=91")).toBe(true)
  fireEvent.keyDown(document, { key: "Escape" })
  await run(194)
  const dialog = await screen.findByRole("dialog", { name: "Deploy job" })
  fireEvent.click(within(dialog).getByText("Cancel"))
  await run(191)
  expect(calls.some((c) => c.method !== "GET")).toBe(false)
  await run(191, undefined, true)
  expect(calls.some((c) => c.method === "DELETE" && c.path === "/preview?preview_id=91")).toBe(true)
})
function Warnings() {
  const command = useJobCommand(42, ["jobs", "42", "detail", ""], undefined, () => {})
  return <WarningActions jobId={42} command={command} />
}
it("195–198 require a looked-up warning and keep Skip behind a dedicated decision", async () => {
  const { run, ids, row, client } = mount(<Warnings />)
  expect(await ids()).toEqual([195, 196, 197, 198])
  expect(client.prepare(await row(196))).toBeUndefined()
  await run(198)
  const dialog = await screen.findByRole("dialog")
  fireEvent.click(within(dialog).getByText("Cancel"))
  await run(196)
  await run(197)
  expect(calls).toEqual([])
  await run(195, "Fix")
  await run(196, undefined, true)
  await run(197, undefined, true)
  await run(198)
  fireEvent.click(within(await screen.findByRole("dialog")).getByText("Acknowledge and skip"))
  await waitFor(() =>
    expect(calls.map((c) => c.path)).toEqual(
      ["file_job", "dismiss", "retry_review", "skip_review"].map((action) => "/api/v1/app/jobs/42/workflow_warnings/15/" + action)
    )
  )
  expect(calls.every((c) => c.body.action_revision === "v3")).toBe(true)
})

it("180–181 reopen a deleted line, explain a contiguous range and reject mixed sides", async () => {
  stubVirtualizerMeasurementsForTest()
  const url = window.location.href
  const original = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollIntoView")
  Object.defineProperty(HTMLElement.prototype, "scrollIntoView", { configurable: true, value: vi.fn() })
  onTestFinished(() => {
    window.history.replaceState(null, "", url)
    if (original) Object.defineProperty(HTMLElement.prototype, "scrollIntoView", original)
    else Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
  })
  window.history.replaceState(null, "", "/jobs/42?tab=source&diff_base=before&diff_head=after&diff_path=app%2Fmodels%2Fuser.rb&diff_anchor=left%3A1%3A")
  const { run, ids } = mount(<SourceTab jobId="42" canReviewDiff coverageInfo={null} initialDiff={{ base: "before", head: "after" }} />)
  await waitFor(() => expect(document.querySelector('[data-diff-anchor="left:1:"]')).toHaveAttribute("aria-current", "location"))
  expect(document.querySelector('[data-diff-anchor="right::1"]')).not.toHaveAttribute("aria-current", "location")
  const start = screen.getByText("old")
  function selectTo(end: HTMLElement) {
    const range = document.createRange()
    range.setStart(start, 0)
    range.setEnd(end, end.childNodes.length)
    window.getSelection()!.removeAllRanges()
    window.getSelection()!.addRange(range)
    fireEvent.mouseUp(end)
  }
  selectTo(screen.getByText("removed"))
  await run(181, "What changed?")
  expect(calls.map((c) => c.body.message_context)).toContain("app/models/user.rb\nbefore\nold\n1–2\nold\nremoved")
  selectTo(screen.getByText("new"))
  expect(await ids()).not.toContain(181)
})

it("194 only starts deployment from the dedicated controls", async () => {
  const { run } = mount(<Delivery />)
  await run(194)
  expect(calls.some((c) => c.method === "POST")).toBe(false)
  fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Deploy" }))
  await waitFor(() => expect(calls.some((c) => c.method === "POST" && c.path === "/deploy")).toBe(true))
})
