import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, useLocation, useNavigate } from "react-router-dom"
import { beforeEach, expect, it, onTestFinished, vi } from "vitest"
import { actionHarness } from "../testing"
import * as scope from "../ActionScope"
import { useSelectedTextActions } from "../selectedText"
import { postJson, postForm, deleteJson, patchJson } from "../../api/client"
import { AttachmentTarget } from "../attachmentActions"
import { useComposerActions } from "../../routes/chat/composerActions"
import { ActionForm } from "../../routes/chat/ActionForm"
import { getDraftAttachments, setDraftAttachments } from "../../routes/chat/attachmentDraftStore"
import { ChatMessage, MessageImageAttachments } from "../../routes/chat/MessageCards"
import type { ChatPayload } from "../../api/chats"
import chat from "./chat"
import chatView from "./chatView"
import selection from "./selection"

vi.mock("../../api/client", async (original) => ({
  ...(await original<typeof import("../../api/client")>()),
  getJson: vi.fn(async () => ({ pins: [] })),
  postJson: vi.fn(),
  postForm: vi.fn(),
  patchJson: vi.fn(),
  deleteJson: vi.fn()
}))

beforeEach(() => {
  vi.mocked(postJson).mockImplementation(async (path) => {
    if (path.endsWith("/discover")) return { rows: chat.commands().map(({ key }) => ({ key })) }
    if (path.endsWith("/lookup")) return { rows: [{ type: "notes", id: "9", revision: "revision", label: "First" }] }
    return { chat: { id: 44 }, redirect_to: "/chats/44" }
  })
  onTestFinished(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
    localStorage.removeItem("syrus.chat.draft.44")
    setDraftAttachments("44", [])
  })
})

function setup() {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  vi.spyOn(scope, "useActionContext").mockReturnValue(harness.context)
  const writeText = vi.fn().mockResolvedValue(undefined)
  const previous = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
  onTestFinished(() => {
    if (previous) Object.defineProperty(navigator, "clipboard", previous)
    else Reflect.deleteProperty(navigator, "clipboard")
  })
  async function row(id: number) {
    const rows = await harness.search()
    const match = rows.find((r) => r.inventory.includes(id))
    if (!match) throw new Error("Missing action " + id + " in " + rows.map((r) => r.key))
    return match
  }
  return { ...harness, row, writeText }
}

it("owns the message, composer, attachment and core selection inventory", () => {
  const commands = [...chat.commands(), ...chatView.commands(), ...selection.commands()]
  const ids = commands.flatMap((c) => c.inventory)
  expect(ids.sort((a, b) => a - b)).toEqual([
    63, 64, 65, 66, 67, 68, 69, 70, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 715, 716, 717, 718, 719, 720, 721, 722, 724
  ])
  expect(commands.filter((c) => c.flow === "confirmation").flatMap((c) => c.inventory)).toEqual([78, 82, 84])
})

function SelectionScreen() {
  useSelectedTextActions()
  const location = useLocation()
  return (
    <>
      <textarea defaultValue="before selected after" />
      <output>
        {location.pathname}
        {location.state?.actionPrompt}
      </output>
    </>
  )
}

it("keeps selected text out of discovery, restores the field and rejects changed text", async () => {
  const { client, context, row, writeText } = setup()
  render(
    <MemoryRouter>
      <SelectionScreen />
    </MemoryRouter>
  )
  const field = screen.getByRole("textbox") as HTMLTextAreaElement
  field.focus()
  field.setSelectionRange(7, 15)
  fireEvent.select(field)
  expect(JSON.stringify(context.snapshot())).not.toContain("before selected")
  const copy = await row(720)
  field.blur()
  await client.prepare(copy)!.execute()
  expect(writeText).toHaveBeenCalledWith("selected")
  expect(document.activeElement).toBe(field)
  const stale = client.prepare(await row(724))!
  fireEvent.change(field, { target: { value: "replaced" } })
  expect(await stale.execute()).toBeUndefined()
  expect(screen.getByRole("status").textContent).toBe("/")
})

it.each([721, 722, 724])("opens an editable destination for selection %i", async (id) => {
  const { client, row } = setup()
  render(
    <MemoryRouter>
      <SelectionScreen />
    </MemoryRouter>
  )
  const field = screen.getByRole("textbox") as HTMLTextAreaElement
  field.focus()
  field.setSelectionRange(7, 15)
  fireEvent.select(field)
  const prepared = client.prepare(await row(id))!
  await act(async () => {
    await prepared.execute()
  })
  if (id === 724) expect(screen.getByRole("status").textContent).toBe("/jobs/newselected")
  else {
    expect(screen.getByRole("status").textContent).toBe("/chats/44")
    expect(localStorage.getItem("syrus.chat.draft.44")).toContain("> selected")
  }
})

it("does not substitute a new focused file for a prepared command", async () => {
  const { client, row, writeText, search } = setup()
  render(
    <MemoryRouter>
      {["one.txt", "two.txt"].map((name) => (
        <AttachmentTarget key={name} file={{ name, url: "/file/" + name, mime_type: "text/plain" }}>
          <button>{name}</button>
        </AttachmentTarget>
      ))}
    </MemoryRouter>
  )
  expect(await search()).toEqual([])
  fireEvent.focus(screen.getByText("one.txt"))
  const old = client.prepare(await row(716))!
  fireEvent.focus(screen.getByText("two.txt"))
  expect(await old.execute()).toBeUndefined()
  expect((await search()).flatMap((r) => r.inventory)).not.toContain(717)
  await client.prepare(await row(716))!.execute()
  expect(writeText).toHaveBeenCalledWith("two.txt")
})

const payload = {
  chat: { id: 1 },
  paths: { app_branch_path: "/branch", app_bookmarks_path: "/bookmarks" },
  queued_messages: [{ id: 8, action_revision: "revision", text: "Queued", app_update_path: "/queue/8", app_delete_path: "/queue/8" }],
  scratchpad_items: [
    { id: 9, action_revision: "revision", content: "First", app_update_path: "/notes/9", app_delete_path: "/notes/9" },
    { id: 10, content: "Last" }
  ]
} as unknown as ChatPayload
function Composer({ draft, insert }: { draft: string; insert: (text: string) => void }) {
  const actions = useComposerActions(payload, ["chats", "1", ""], {
    draft,
    insert,
    busy: false,
    focus: () => {},
    attach: () => {},
    schedule: () => {},
    queue: draft ? { run: vi.fn() } : undefined,
    shell: null,
    updateShell: () => {}
  })
  return actions.form ? <ActionForm spec={actions.form} close={actions.close} /> : null
}

it("quotes the focused message and opens the selected scratchpad draft without mutating on cancel", async () => {
  const { row, client, signal, search, writeText } = setup()
  const insert = vi.fn()
  render(
    <MemoryRouter>
      <QueryClientProvider client={new QueryClient()}>
        <Composer draft="" insert={insert} />
        <button>Other page control</button>
        <ChatMessage
          item={{ type: "message", role: "user", id: 4, text: "Original", bookmarkable: true }}
          prefix=""
          payload={payload}
          queryKey={["chats", "1", ""]}
          onNotice={() => {}}
        />
      </QueryClientProvider>
    </MemoryRouter>
  )
  fireEvent.focus(screen.getByRole("article"))
  expect((await search()).flatMap((r) => r.inventory)).not.toContain(75)
  await client.prepare(await row(63))!.execute()
  expect(writeText).toHaveBeenCalledWith("Original")
  await client.prepare(await row(64))!.execute()
  expect(writeText).toHaveBeenCalledWith(location.origin + "/chats/1#message-4")
  await client.prepare(await row(70))!.execute()
  expect(insert).toHaveBeenCalledWith("> Original\n\n")
  const pendingCopy = client.prepare(await row(63))!
  fireEvent.pointerDown(screen.getByText("Other page control"))
  expect(await pendingCopy.execute()).toBeUndefined()
  expect((await search()).flatMap((item) => item.inventory)).not.toContain(63)
  const edit = await row(80)
  const [choice] = await client.lookup(edit, "", signal)
  expect(client.prepare(edit)).toBeUndefined()
  await act(async () => {
    await client.prepare(edit, null, choice)!.execute()
  })
  const modal = screen.getByRole("dialog")
  expect(within(modal).getByRole("textbox")).toHaveProperty("value", "First")
  fireEvent.click(within(modal).getByText("Cancel"))
  expect(screen.queryByRole("dialog")).toBeNull()
  const remove = await row(82)
  const [target] = await client.lookup(remove, "", signal)
  expect(await client.prepare(remove, null, target)!.execute()).toBeUndefined()
})

it("downloads the focused attachment, opens its viewer and reuploads it into a new unsent draft", async () => {
  const { client, row } = setup()
  const file = { id: 21, name: "plot.png", mime_type: "image/png", url: "/chats/1/files/21" }
  const write = vi.fn(async (images: { data: { "image/png": Promise<Blob> } }[]) => {
    expect((await images[0].data["image/png"]).type).toBe("image/png")
  })
  Object.assign(navigator.clipboard, { write })
  vi.stubGlobal(
    "ClipboardItem",
    class {
      constructor(public data: unknown) {}
    }
  )
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => new Response(new Blob(["image"], { type: "image/png" })))
  )
  vi.mocked(postForm).mockResolvedValue({ ...file, id: 51, size: 5, url: "/chats/44/files/51" })
  render(
    <MemoryRouter>
      <MessageImageAttachments attachments={[file]} />
    </MemoryRouter>
  )
  fireEvent.focus(screen.getByRole("button", { name: "Open plot.png" }))
  await client.prepare(await row(715))!.execute()
  expect(click.mock.instances[0]).toMatchObject({ download: "plot.png", href: location.origin + file.url })
  await client.prepare(await row(717))!.execute()
  expect(write).toHaveBeenCalled()
  await act(async () => {
    await client.prepare(await row(719))!.execute()
  })
  expect(getDraftAttachments("44")).toMatchObject([{ id: 51, name: file.name, url: "/chats/44/files/51" }])
  await act(async () => {
    await client.prepare(await row(718))!.execute()
  })
  expect(screen.getByRole("dialog")).toBeTruthy()
})

it("restores a selected range after the action dialog is dismissed", async () => {
  const { row } = setup()
  render(
    <MemoryRouter>
      <SelectionScreen />
    </MemoryRouter>
  )
  const field = screen.getByRole("textbox") as HTMLTextAreaElement
  field.focus()
  field.setSelectionRange(7, 15)
  fireEvent.select(field)
  const dialog = document.createElement("dialog")
  document.body.append(dialog)
  dialog.tabIndex = -1
  dialog.focus()
  field.setSelectionRange(0, 0)
  fireEvent(document, new Event("selectionchange"))
  expect((await row(720)).label).toBe("Copy text")
  await act(async () => dialog.remove())
  expect(field.selectionStart).toBe(7)
  expect(field.selectionEnd).toBe(15)
})

it("applies pin, unpin and bookmark operations to the same message, and prefills its job form", async () => {
  const { client, row } = setup()
  render(
    <MemoryRouter>
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <Composer draft="" insert={() => {}} />
        <ChatMessage
          item={{ type: "message", role: "user", id: 12, text: "Implement this", pinnable: true, bookmarkable: true }}
          prefix=""
          payload={payload}
          queryKey={["chats", "1", ""]}
          onNotice={() => {}}
        />
        <SelectionScreen />
      </QueryClientProvider>
    </MemoryRouter>
  )
  fireEvent.focus(screen.getByRole("article"))
  await client.prepare(await row(65))!.execute()
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/chats/1/pins", { message_id: 12 })
  await client.prepare(await row(66))!.execute()
  expect(deleteJson).toHaveBeenCalledWith("/api/v1/app/chats/1/pins/12")
  await act(async () => {
    await client.prepare(await row(67))!.execute()
  })
  const dialog = within(screen.getByRole("dialog"))
  fireEvent.change(dialog.getByRole("textbox"), { target: { value: "Proposal" } })
  await act(async () => {
    fireEvent.click(dialog.getByRole("button", { name: "Bookmark message" }))
  })
  expect(postJson).toHaveBeenCalledWith("/bookmarks", { message_id: 12, chat_bookmark: { label: "Proposal" } })
  await act(async () => {
    await client.prepare(await row(69))!.execute()
  })
  expect(screen.getByRole("status").textContent).toBe("/jobs/newImplement this")
})

it("hands the selected question to its own controls and stops only a confirmed running command", async () => {
  const { client, row, signal } = setup()
  const shell = {
    id: 31,
    chat_session_id: 1,
    running: true,
    cancellable: true,
    command: "pwd",
    started_at: null,
    finished_at: null,
    outcome: null,
    exit_status: null,
    output: null
  }
  function Controls() {
    useComposerActions(
      {
        ...payload,
        agent_questions: [{ id: 22, questions: [{ question: "When?", options: null, multiple: false }], asked_at: null, app_answer_path: "/answer" }]
      },
      ["chats", "1", ""],
      {
        draft: "",
        insert: () => {},
        busy: false,
        focus: () => {},
        attach: () => {},
        schedule: () => {},
        shell,
        updateShell: () => {}
      }
    )
    return (
      <div id="agent-question-22">
        <textarea aria-label="When?" />
      </div>
    )
  }
  render(
    <QueryClientProvider client={new QueryClient()}>
      <Controls />
    </QueryClientProvider>
  )
  async function pick(id: number, type: string, targetId: string) {
    const command = await row(id)
    vi.mocked(postJson).mockResolvedValueOnce({ rows: [{ type, id: targetId, revision: "1", label: "Selected" }] })
    const [choice] = await client.lookup(command, "", signal)
    return client.prepare(command, null, choice)!
  }
  await (await pick(83, "questions", "22")).execute()
  expect(document.activeElement).toBe(screen.getByLabelText("When?"))
  expect(await (await pick(84, "shell", "32")).execute(true)).toMatchObject({ status: "cancelled" })
  const stop = await pick(84, "shell", "31")
  await stop.execute()
  expect(postJson).not.toHaveBeenCalledWith("/api/v1/app/chats/1/shell_commands/31/cancel")
  await stop.execute(true)
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/chats/1/shell_commands/31/cancel")
})

it.each([false, true])("restores the original selection on return with delayed rendering %s", async (delayed) => {
  let loading = false
  const { client, row } = setup()
  function Shell() {
    useSelectedTextActions()
    const navigate = useNavigate()
    if (useLocation().pathname !== "/") return <button onClick={() => navigate(-1)}>Cancel</button>
    return loading ? <p>Loading</p> : <textarea id="draft" defaultValue="one two" />
  }
  const view = render(
    <MemoryRouter>
      <Shell />
    </MemoryRouter>
  )
  const field = screen.getByRole("textbox") as HTMLTextAreaElement
  field.focus()
  field.setSelectionRange(4, 7)
  fireEvent.select(field)
  await act(async () => {
    await client.prepare(await row(724))!.execute()
  })
  loading = delayed
  fireEvent.click(screen.getByText("Cancel"))
  if (delayed) {
    expect(screen.getByText("Loading")).toBeInTheDocument()
    loading = false
    view.rerender(
      <MemoryRouter>
        <Shell />
      </MemoryRouter>
    )
  }
  const restored = screen.getByRole("textbox") as HTMLTextAreaElement
  await waitFor(() => expect(restored.selectionStart).toBe(4))
  expect(restored.selectionEnd).toBe(7)
})

it.each(["Other control", "Unavailable file"])("keeps the file through dialog focus and retires it on %s", async (destination) => {
  const { client, row, search, writeText } = setup()
  render(
    <MemoryRouter>
      <AttachmentTarget file={{ name: "one.txt", url: "/one", mime_type: "text/plain" }}>
        <button>File</button>
      </AttachmentTarget>
      <div role="dialog">
        <input aria-label="Actions" />
      </div>
      <button>Other control</button>
      <AttachmentTarget file={{ name: "missing", url: "", mime_type: "text/plain" }}>
        <button>Unavailable file</button>
      </AttachmentTarget>
    </MemoryRouter>
  )
  screen.getByText("File").focus()
  const copy = client.prepare(await row(716))!
  screen.getByLabelText("Actions").focus()
  await copy.execute()
  expect(writeText).toHaveBeenCalledWith("one.txt")
  const prepared = client.prepare(await row(716))!
  screen.getByText(destination).focus()
  expect(await prepared.execute()).toBeUndefined()
  expect((await search()).flatMap((item) => item.inventory)).not.toContain(716)
})

it.each([77, 78, 79, 80, 81, 82])("applies composer action %i to the reviewed draft", async (id) => {
  const { client, row, signal } = setup()
  render(
    <QueryClientProvider client={new QueryClient()}>
      <Composer draft="" insert={() => {}} />
    </QueryClientProvider>
  )
  const command = await row(id)
  const queued = id === 77 || id === 78
  const target = queued ? { type: "queued", id: "8", label: "Queued" } : { type: "notes", id: "9", label: "First" }
  if (command.target === "explicit") vi.mocked(postJson).mockResolvedValueOnce({ rows: [{ ...target, revision: "revision" }] })
  const choice = command.target === "explicit" ? (await client.lookup(command, "", signal))[0] : undefined
  const prepared = client.prepare(command, null, choice)!
  const path = queued ? "/queue/8?action_revision=revision" : "/notes/9?action_revision=revision"
  if (id === 78 || id === 82) {
    vi.mocked(deleteJson).mockResolvedValueOnce(payload)
    await prepared.execute()
    expect(deleteJson).not.toHaveBeenCalledWith(path)
    await prepared.execute(true)
    expect(deleteJson).toHaveBeenCalledWith(path)
    return
  }
  await act(async () => {
    await prepared.execute()
  })
  const form = within(screen.getByRole("dialog"))
  if (id === 79) vi.mocked(postJson).mockResolvedValueOnce(payload)
  else vi.mocked(patchJson).mockResolvedValueOnce(payload)
  fireEvent.change(form.getByRole(id === 81 ? "combobox" : "textbox"), { target: { value: id === 81 ? "1" : "Revised" } })
  await act(async () => {
    fireEvent.click(form.getByRole("button", { name: command.label }))
  })
  expect(screen.queryByRole("dialog")).toBeNull()
  if (id === 81) expect(patchJson).toHaveBeenCalledWith("/api/v1/app/chats/1/scratchpad_items/reorder", { ids: [10, 9], previous_order: [9, 10] })
  else if (id === 79) expect(postJson).toHaveBeenCalledWith("/api/v1/app/chats/1/scratchpad_items", { scratchpad_item: { content: "Revised" } })
  else expect(patchJson).toHaveBeenCalledWith(path, queued ? { chat_message: { text: "Revised" } } : { scratchpad_item: { content: "Revised" } })
})
