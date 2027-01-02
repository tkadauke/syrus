import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { ActionScope } from "../ActionScope"
import { ChatSettingsDialog } from "../../routes/chat/WorkspacePanels"
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import type { ChatPayload } from "../../api/chats"
import { postJson } from "../../api/client"
import { chatPayload } from "../../test/app/chatPayloads"
import { useChatActions } from "../../routes/chat/actionContext"
import { registerActions } from "../providers"
import { actionHarness, fixtureCommand, scope } from "../testing"
import provider from "./chat"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn() }))
afterEach(() => {
  cleanup()
  vi.clearAllMocks()
})

const target = { type: "chat", id: "17", revision: "3||||" }
const context = { ...scope, current: target, selection: [] }

it("assigns each core Chat inventory row once and keeps coding submission protected", () => {
  const commands = provider.commands(context)
  const ids = [...Array.from({ length: 30 }, (_, i) => 33 + i), ...Array.from({ length: 12 }, (_, i) => 528 + i)]
  // Plugins own 59 and 60. Stack repair (532) requires a separate admin plan and approval.
  const inventory = commands.flatMap((command) => command.inventory)
  expect(inventory).not.toContain(532)
  expect(inventory).toEqual(ids.filter((id) => ![59, 60, 532].includes(id)))
  expect(commands.find((command) => command.inventory.includes(533))).toMatchObject({ flow: "protected" })
  expect(commands.every((command) => command.label && !command.label.includes("actions."))).toBe(true)
})

function setup() {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  harness.context.publish({ current: target })
  const payload = chatPayload({ id: 17 }) as unknown as ChatPayload
  payload.action_revision = target.revision
  payload.chat.entity_revision = 3
  const open = vi.fn()
  const refresh = vi.fn()
  const find = vi.fn()
  const bookmarks = vi.fn()
  function Workspace() {
    useChatActions({ payload, tabs: ["pinned"], open, refresh, bookmarks, find })
    return <textarea aria-label="Draft" defaultValue="Keep this draft" />
  }
  render(<Workspace />)
  const writes: unknown[] = []
  vi.mocked(postJson).mockImplementation(async (path, data) => {
    if (path.endsWith("/discover"))
      return { rows: ["rename", "pins", "clear_messages", "start_loop", "copy_link", "find", "bookmarks"].map((key) => ({ key })) }
    writes.push({ path, data })
  })
  return { ...harness, open, writes, find, bookmarks }
}

it("opens a real rename form, preserves drafts on Back and submits the reviewed chat identity", async () => {
  const { client, search, writes } = setup()
  const rename = async () => client.prepare((await search("Rename chat"))[0])!
  const first = await rename()
  const cancelled = first.execute()
  fireEvent.click(await screen.findByRole("button", { name: "Back" }))
  expect(await cancelled).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
  const next = await rename()
  const saved = next.execute()
  fireEvent.change(await screen.findByRole("textbox", { name: "New title" }), { target: { value: "Revised" } })
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  expect(await saved).toMatchObject({ status: "completed" })
  expect(writes).toEqual([{ path: "/api/v1/app/chats/17/actions/rename", data: { account: 1, revision: target.revision, name: "Revised" } }])
  expect(screen.getByDisplayValue("Keep this draft")).toBeTruthy()
})

it("opens the mounted pinned tab and retires a destructive confirmation on chat change", async () => {
  const { client, search, context, open, writes } = setup()
  const pins = client.prepare((await search("Show pinned"))[0])!
  await act(async () => {
    await pins.execute()
  })
  expect(open).toHaveBeenCalledWith("pinned")
  const clear = client.prepare((await search("Clear messages"))[0])!
  expect(await clear.execute()).toBeUndefined()
  context.publish({ current: { ...target, id: "18" } })
  expect(await clear.execute(true)).toBeUndefined()
  expect(writes).toEqual([])
})

it("captures loop values before confirmation and rejects malformed input", async () => {
  const { client, search, writes } = setup()
  const [row] = await search("Start agent loop")
  expect(() => client.prepare(row, { prompt: " " })).toThrow()
  const values = { prompt: "Review changes", interval_seconds: "120" }
  const loop = client.prepare(row, values)!
  values.prompt = "Replacement"
  await loop.execute()
  expect(writes).toEqual([])
  await loop.execute(true)
  expect(writes).toEqual([expect.objectContaining({ data: expect.objectContaining({ prompt: "Review changes" }) })])
})

it("opens the owner find and bookmark controls and copies the private link without sharing", async () => {
  const { client, search, writes, find, bookmarks } = setup()
  const clipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  const writeText = vi.fn()
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } })
  onTestFinished(() => {
    if (clipboard) Object.defineProperty(navigator, "clipboard", clipboard)
    else Reflect.deleteProperty(navigator, "clipboard")
  })
  for (const label of ["Find in conversation", "Show bookmarks", "Copy chat link"]) {
    const [row] = await search(label)
    expect(await client.prepare(row)!.execute()).toMatchObject({ status: "completed" })
  }
  expect(find).toHaveBeenCalled()
  expect(bookmarks).toHaveBeenCalled()
  expect(writeText).toHaveBeenCalledWith(new URL("/chats/17", window.location.origin).href)
  expect(writes).toEqual([])
})

function openSettingsActions(plugins: string[] = []) {
  const payload = chatPayload({ id: 17 }) as unknown as ChatPayload
  payload.action_revision = target.revision
  payload.chat.entity_revision = 3
  const writes: unknown[] = []
  vi.mocked(postJson).mockImplementation(async (path, data) => {
    if (path.endsWith("/discover"))
      return {
        rows: [
          { key: "rename" },
          { key: "fork" },
          { key: "new_in_repository" },
          { key: "start_loop" },
          { key: "clear_messages" },
          { key: "switch_provider", disabled: "Wait for this turn to finish." }
        ]
      }
    if (path.startsWith("/api/v1/app/chats")) writes.push({ path, data })
  })
  const close = vi.fn()
  function Workspace() {
    useChatActions({ payload, tabs: [], open: vi.fn(), refresh: vi.fn(), bookmarks: vi.fn(), find: vi.fn() })
    return <ChatSettingsDialog payload={payload} prefix="" queryKey={["chats", "17", ""]} onClose={close} />
  }
  render(
    <MemoryRouter>
      <QueryClientProvider client={new QueryClient()}>
        <ActionScope bootstrap={{ current_user: { id: 1, admin: false, role: "user", locale: "en" }, app: { enabled_plugins: plugins } }}>
          <Workspace />
        </ActionScope>
      </QueryClientProvider>
    </MemoryRouter>
  )
  fireEvent.click(screen.getByRole("button", { name: "Chat actions" }))
  return { writes, close }
}

it("keeps plugin actions usable when Chat discovery times out and restores core commands on retry", async () => {
  const remove = registerActions("action_library", "chat", {
    default: { source: "browser", commands: () => [fixtureCommand({ group: "Chat", label: "Open notebook", flow: "direct" })] }
  })!
  onTestFinished(remove)
  vi.mocked(postJson).mockRejectedValueOnce(new DOMException("Timed out", "TimeoutError"))
  const { writes } = openSettingsActions(["action_library"])
  expect(await screen.findByRole("button", { name: /Open notebook/ })).toBeEnabled()
  expect(screen.getByRole("alert")).toHaveTextContent("Some chat actions could not be loaded.")
  expect(screen.queryByRole("button", { name: /Rename chat/ })).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Retry" }))
  expect(await screen.findByRole("button", { name: /Rename chat/ })).toBeEnabled()
  expect(screen.getByRole("button", { name: /Open notebook/ })).toBeEnabled()
  expect(screen.queryByRole("alert")).toBeNull()
  expect(writes).toEqual([])
})

it("distinguishes unavailable Chat discovery from a successful search with no matches", async () => {
  vi.mocked(postJson).mockResolvedValueOnce({ failed: true, rows: [] })
  openSettingsActions()
  expect(await screen.findByRole("alert")).toBeVisible()
  expect(screen.queryByText("No eligible choices.")).toBeNull()
  fireEvent.change(screen.getByRole("textbox", { name: "Chat actions" }), { target: { value: "no such command" } })
  expect(await screen.findByText("No eligible choices.")).toBeVisible()
  expect(screen.queryByRole("alert")).toBeNull()
})

it("consumes Enter in action search before focusing the rename editor", async () => {
  const { writes } = openSettingsActions()
  const search = screen.getByRole("textbox", { name: "Chat actions" })
  fireEvent.change(search, { target: { value: "rename" } })
  await screen.findByRole("button", { name: /Rename chat/ })
  expect(fireEvent.keyDown(search, { key: "Enter" })).toBe(false)
  expect(await screen.findByRole("textbox", { name: "New title" })).toHaveFocus()
  expect(writes).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(await screen.findByDisplayValue("rename")).toBeVisible()
})

it("requires a checked message and sends its identity when forking", async () => {
  const { writes, close } = openSettingsActions()
  fireEvent.click(await screen.findByRole("button", { name: /Fork with selected context/ }))
  const message = await screen.findByRole("checkbox", { name: /Discuss aqueducts/ })
  const save = screen.getByRole("button", { name: "Save" })
  expect(save).toBeDisabled()
  fireEvent.click(message)
  expect(message).toBeChecked()
  fireEvent.click(save)
  await vi.waitFor(() => expect(close).toHaveBeenCalled())
  expect(writes).toEqual([{ path: "/api/v1/app/chats/17/actions/fork", data: expect.objectContaining({ message_ids: ["9"] }) }])
})

it("runs a scoped Chat settings action after review and returns to the previous search on Back", async () => {
  const { writes, close } = openSettingsActions()
  expect(await screen.findByRole("button", { name: /New chat in repository.*Choose repository/ })).toBeVisible()
  expect(screen.getByRole("button", { name: /Rename chat.*CHAT-17/ })).toBeVisible()
  expect(screen.getByRole("button", { name: /Change agent/ })).toBeDisabled()
  fireEvent.change(screen.getByRole("textbox", { name: "Chat actions" }), { target: { value: "Clear messages" } })
  fireEvent.click(await screen.findByRole("button", { name: /Clear messages/ }))
  fireEvent.click(await screen.findByRole("button", { name: "Cancel" }))
  expect(screen.getByDisplayValue("Clear messages")).toBeTruthy()
  expect(writes).toEqual([])
  fireEvent.change(screen.getByRole("textbox", { name: "Chat actions" }), { target: { value: "loop" } })
  fireEvent.click(await screen.findByRole("button", { name: /Start agent loop/ }))
  fireEvent.change(await screen.findByRole("textbox", { name: "Instructions for the agent" }), { target: { value: "Read the report" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  expect(screen.getByText("Read the report")).toBeVisible()
  expect(screen.getByText("After each turn")).toBeVisible()
  expect(writes).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
  await vi.waitFor(() => expect(close).toHaveBeenCalled())
  expect(writes).toEqual([
    { path: "/api/v1/app/chats/17/actions/start_loop", data: { account: 1, revision: target.revision, prompt: "Read the report", interval_seconds: "" } }
  ])
})

it("reviews the loop interval with units and submits only the revised schedule", async () => {
  const { writes, close } = openSettingsActions()
  fireEvent.click(await screen.findByRole("button", { name: /Start agent loop/ }))
  fireEvent.change(await screen.findByRole("textbox", { name: "Instructions for the agent" }), { target: { value: "Review open tasks" } })
  const interval = screen.getByRole("spinbutton", { name: /Interval in seconds/ })
  fireEvent.change(interval, { target: { value: "300" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  expect(screen.getByText("Every 300 seconds")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(interval).toHaveValue(300)
  fireEvent.change(interval, { target: { value: "600" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  expect(screen.getByText("Every 600 seconds")).toBeVisible()
  expect(writes).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
  await vi.waitFor(() => expect(close).toHaveBeenCalled())
  expect(writes).toEqual([
    { path: "/api/v1/app/chats/17/actions/start_loop", data: expect.objectContaining({ prompt: "Review open tasks", interval_seconds: "600" }) }
  ])
})
