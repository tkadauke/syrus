import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson, patchJson } from "@app/api/client"
import { ChatPreviewWorkspace } from "@app/routes/chat/WorkspacePanels"
import { registerActions } from "@app/actions/providers"
import { fetchPreviewPanelHistory, type ChatPreviewPanel } from "@app/api/chats"
import preview from "./preview"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn(), patchJson: vi.fn() }))
vi.mock("@app/api/chats", async (original) => ({
  ...(await original<typeof import("@app/api/chats")>()),
  fetchPreviewPanelHistory: vi.fn(),
  fetchChatPreviewPanelAccessToken: async () => ({ token: "temporary", url: "https://frame.example", expires_in: 30 })
}))

const panel: ChatPreviewPanel = {
  id: 2,
  title: "Plan",
  file_count: 1,
  visibility: "private",
  action_owner: "mockups",
  action_revision: "stamp",
  url: "https://preview.example",
  app_export_path: "/export",
  app_visibility_path: "/visibility",
  app_token_path: "/token",
  app_file_base_path: "/files",
  app_close_path: "/close",
  current_version_id: 11,
  entry_path: "index.html",
  entry_content_type: "text/html",
  entry_viewer_kind: "html",
  versions: [11, 10].map((id) => ({ id, entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html", created_at: "2026-01-01" }))
}

function setup(delayed = false) {
  const harness = actionHarness(preview)
  onTestFinished(harness.dispose)
  let context: ReturnType<typeof useActionContext>
  function Panel() {
    context = useActionContext()
    return (
      <ChatPreviewWorkspace
        panel={delayed ? { ...panel, versions: panel.versions.slice(0, 1) } : panel}
        chat="7"
        queryKey={["chats", "7"]}
        onNotice={() => {}}
      />
    )
  }
  const queries = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  if (!delayed) queries.setQueryData(["preview_panel_versions", 2, 11], panel)
  const workspace = (plugins: string[]) => (
    <MemoryRouter initialEntries={[location.pathname + location.search]}>
      <QueryClientProvider client={queries}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: plugins } }}>
          <Panel />
        </ActionScope>
      </QueryClientProvider>
    </MemoryRouter>
  )
  const view = render(workspace(["mockups"]))
  const publish = () => harness.context.publish({ focus: context!.snapshot().focus })
  publish()
  vi.mocked(postJson).mockImplementation(async (path, body) => {
    const { focus } = harness.context.snapshot()
    if (path.endsWith("/discover")) return { rows: preview.commands(harness.context.snapshot()).map(({ key }) => ({ key })) }
    const proposal = (body as { command: string }).command === "attach"
    return {
      rows: [
        proposal
          ? { type: "proposal", id: "4", revision: "edit", label: "Build" }
          : { type: "preview_version", id: "10", revision: focus!.revision, label: "v10" }
      ]
    }
  })
  vi.mocked(patchJson).mockReset().mockResolvedValue({})
  async function prepare(id: number, value?: string) {
    const row = (await harness.search()).find((row) => row.inventory.includes(id))!
    const choice = row.target === "explicit" ? (await harness.client.lookup(row, "", harness.signal))[0] : undefined
    return harness.client.prepare(row, value, choice)!
  }
  return { ...harness, prepare, publish, disable: () => view.rerender(workspace([])) }
}

it("covers 302–309 and compares and switches exact sandboxed versions", async () => {
  const { search, prepare, publish } = setup()
  expect((await search()).flatMap((row) => row.inventory)).toEqual([302, 303, 304, 305, 306, 307, 308, 309])
  await act(async () => {
    await (await prepare(309)).execute()
  })
  const frames = await screen.findAllByTitle("Plan")
  await waitFor(() => expect(screen.getAllByTitle("Plan").map((frame) => new URL(frame.getAttribute("src")!).searchParams.get("v"))).toEqual(["11", "10"]))
  expect(frames[0]).toHaveAttribute("sandbox")
  await act(async () => {
    await (await prepare(306)).execute()
  })
  publish()
  expect(await screen.findByRole("link", { name: /Export Plan/ })).toHaveAttribute("href", "/export?v=10")
  const copy = vi.fn()
  const before = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  onTestFinished(() => {
    if (before) Object.defineProperty(navigator, "clipboard", before)
    else Reflect.deleteProperty(navigator, "clipboard")
  })
  Object.defineProperty(navigator, "clipboard", { value: { writeText: copy }, configurable: true })
  await (await prepare(305)).execute()
  expect(copy).toHaveBeenCalledWith(location.origin + "/chats/7?workspace=preview%3A2&version=10")
  await (await prepare(307)).execute()
  expect(patchJson).toHaveBeenCalledWith("/api/v1/app/chats/7/proposals/4", {
    attach_preview: { account: 1, panel: 2, version: 10, revision: "10/11/stamp", proposal_revision: "edit" }
  })
})

it("does not execute a stale close or an empty rename, and withdraws results when disabled", async () => {
  const { prepare, context, search, disable } = setup()
  expect((await (await prepare(303, " ")).execute())?.status).toBe("cancelled")
  const close = await prepare(304)
  disable()
  expect(screen.queryByTitle("Plan")).toBeNull()
  context.update({ ...scope, plugins: [] })
  expect(await close.execute()).toBeUndefined()
  expect(patchJson).not.toHaveBeenCalled()
  expect(await search()).toEqual([])
})

it("opens an exact linked version, constrains the viewport and exports that version without credentials", async () => {
  const original = location.href
  history.replaceState(null, "", "/chats/7?workspace=preview%3A2&version=10")
  onTestFinished(() => history.replaceState(null, "", original))
  const { prepare } = setup()
  const frame = await screen.findByTitle("Plan")
  expect(new URL(frame.getAttribute("src")!).searchParams.get("v")).toBe("10")
  await act(async () => {
    await (await prepare(308)).execute()
  })
  expect(frame.closest('[style*="max-width"]')).toHaveStyle({ maxWidth: "390px" })
  const downloads: string[] = []
  const download = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (this: HTMLAnchorElement) {
    downloads.push(this.href)
  })
  onTestFinished(() => download.mockRestore())
  await (await prepare(302)).execute()
  expect(downloads).toEqual([location.origin + "/export?v=10"])
})

it("refuses a missing linked version instead of opening the latest", async () => {
  const original = location.href
  history.replaceState(null, "", "/chats/7?workspace=preview%3A2&version=999")
  onTestFinished(() => history.replaceState(null, "", original))
  const { search } = setup()
  expect(await screen.findByText(/could not be loaded/)).toBeVisible()
  expect(screen.queryByTitle("Plan")).toBeNull()
  expect(await search()).toEqual([])
})

it("refreshes both version actions in an open dialog as history arrives", async () => {
  const unregister = registerActions("mockups", "preview", { default: preview })
  onTestFinished(() => unregister?.())
  let finish!: (data: ChatPreviewPanel) => void
  vi.mocked(fetchPreviewPanelHistory).mockReturnValue(
    new Promise((resolve) => {
      finish = resolve
    })
  )
  setup(true)
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  for (const name of [/Switch version/, /Compare versions/]) {
    const button = await screen.findByRole("button", { name })
    expect(button).toBeDisabled()
    expect(button).toHaveTextContent("Loading versions")
  }
  await act(async () => finish(panel))
  for (const name of [/Switch version/, /Compare versions/]) {
    await waitFor(() => expect(screen.getByRole("button", { name })).toBeEnabled())
  }
  fireEvent.click(screen.getByRole("button", { name: /Compare versions/ }))
  fireEvent.click(await screen.findByRole("button", { name: "v10" }))
  await waitFor(() => expect(screen.getAllByTitle("Plan").map((frame) => new URL(frame.getAttribute("src")!).searchParams.get("v"))).toEqual(["11", "10"]))
})

it("explains failed history separately from a single version", async () => {
  const unregister = registerActions("mockups", "preview", { default: preview })
  onTestFinished(() => unregister?.())
  vi.mocked(fetchPreviewPanelHistory).mockRejectedValue(new Error("Unavailable"))
  setup(true)
  fireEvent.keyDown(document, { key: ">" })
  await waitFor(() => expect(screen.getByRole("button", { name: /Compare versions/ })).toHaveTextContent("Version history could not be loaded"))
})

it("retries discovery and version lookup separately from a successful empty search", async () => {
  const unregister = registerActions("mockups", "preview", { default: preview })
  onTestFinished(() => unregister?.())
  setup()
  vi.mocked(postJson).mockRejectedValueOnce(new DOMException("Timeout", "TimeoutError"))
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  const retry = () => screen.findByRole("button", { name: "Retry" })
  fireEvent.click(await retry())
  const compare = await screen.findByRole("button", { name: /Compare versions/ })
  vi.mocked(postJson).mockResolvedValueOnce({ rows: [], failed: true })
  fireEvent.click(compare)
  fireEvent.click(await retry())
  expect(await screen.findByRole("button", { name: "v10" })).toBeEnabled()
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  fireEvent.change(screen.getByRole("textbox", { name: /Search actions/ }), { target: { value: "nonexistent" } })
  expect(await screen.findByText("No matches")).toBeVisible()
  expect(screen.queryByRole("button", { name: "Retry" })).toBeNull()
})
