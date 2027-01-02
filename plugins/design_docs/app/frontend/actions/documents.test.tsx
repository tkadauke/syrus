import { fireEvent, screen, waitFor, within } from "@testing-library/react"
import { beforeEach, expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import { loadPluginModule } from "@app/i18n"
import provider from "./documents"

const current = { type: "design_doc", id: "42", revision: "2-base" }
const section = { type: "design_doc_section", id: "42:0", revision: "2-base" }
const doc = {
  id: 42,
  display_id: "DOC-42",
  title: "Library",
  current_version_number: 2,
  canonical_revision: "base",
  rendered_markdown: "# Loans\nLoan terms",
  sections: [{ text: "Loans", start_offset: 0, end_offset: 18 }],
  permissions: { can_write_canonical: true },
  repositories: [],
  threads: [],
  suggestions: []
}

beforeEach(async () => {
  await loadPluginModule("design_docs", async () => ({ default: provider }))
  if (!HTMLDialogElement.prototype.showModal)
    HTMLDialogElement.prototype.showModal = function () {
      this.open = true
    }
})

function setup(focus = section, detail = doc) {
  const h = actionHarness(provider)
  onTestFinished(h.dispose)
  h.context.publish({ current, focus })
  const writes: { path: string; body: Record<string, unknown> }[] = []
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = new URL(String(input), window.location.href).pathname
    if (path.endsWith("/discover"))
      return jsonResponse({ failed: false, rows: provider.commands(h.context.snapshot()).map(({ key }) => ({ key, disabled: null })) })
    if (path.endsWith("/lookup")) return jsonResponse({ failed: false, rows: [{ ...current, label: "Library" }] })
    if (init?.method === "POST" || init?.method === "PATCH") {
      writes.push({ path, body: JSON.parse(String(init.body)) })
      return jsonResponse({ canonical_revision: "next", redirect_to: "#chat", design_doc: detail })
    }
    if (path.endsWith("/chats/new")) return jsonResponse({ repositories: [{ id: 17, slug: "library/catalog" }] })
    if (path.endsWith("/versions")) return jsonResponse({ versions: [{ id: 3, version_number: 1 }], pagination: { total_pages: 1 } })
    if (path.endsWith("/threads")) return jsonResponse({ design_doc: { id: 42 }, version: { markdown: "Earlier terms" }, threads: [] })
    if (path.endsWith("/design_docs"))
      return jsonResponse({ controls: { columns: { optional: [{ key: "owner", title: "Owner" }] } }, preferences: { visible_columns: [] } })
    return jsonResponse({ design_doc: detail })
  })
  onTestFinished(() => fetch.mockRestore())
  async function prepare(id: number) {
    const row = (await h.search()).find((item) => item.inventory.includes(id))!
    return h.client.prepare(row)!
  }
  return { ...h, writes, prepare, fetch }
}

it("covers 277–290 with localized labels, direct commands and confirmation gates", async () => {
  const { search } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory).sort()).toEqual(Array.from({ length: 14 }, (_, index) => 277 + index))
  expect(rows.find((row) => row.key === "new")).toMatchObject({ label: "New design doc", group: "Document", target: "global" })
  expect(rows.filter((row) => row.flow === "confirmation").map((row) => row.key)).toEqual(["accept", "reject"])
  expect(rows.filter((row) => row.flow === "direct").map((row) => row.key)).toEqual(["resolve", "copy", "export"])
})

it("requires an explicit choice outside a document and retires it on plugin disable", async () => {
  const { context, client, signal, search, writes } = setup()
  context.update({ ...scope, route: "/" })
  const [row] = await search("edit document")
  expect(client.prepare(row)).toBeUndefined()
  const [choice] = await client.lookup(row, "Library", signal)
  const edit = client.prepare(row, undefined, choice)!
  context.update({ ...scope, plugins: [] })
  expect(await edit.execute()).toBeUndefined()
  expect(await search()).toEqual([])
  expect(writes).toEqual([])
})

it("277 cancels creation and 279 previews Markdown without saving", async () => {
  const { prepare, writes } = setup()
  const creation = (await prepare(277)).execute()
  fireEvent.click(await screen.findByRole("button", { name: "Cancel" }))
  expect(await creation).toMatchObject({ status: "cancelled" })
  const preview = (await prepare(279)).execute()
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "# Revised" } })
  expect(screen.getByRole("heading", { name: "Revised" })).toBeTruthy()
  fireEvent.click(screen.getByRole("button", { name: "Close" }))
  await preview
  expect(writes).toEqual([])
})

it("281 lets the author correct a rejected comment without changing its target", async () => {
  const { prepare, fetch, writes } = setup()
  const result = (await prepare(281)).execute()
  const input = await screen.findByRole("textbox", { name: "Comment" })
  const submit = screen.getByRole("button", { name: "Add comment" })
  fireEvent.change(input, { target: { value: "   " } })
  fireEvent.click(submit)
  await screen.findByRole("alert")
  expect(writes).toEqual([])
  fireEvent.change(input, { target: { value: "First attempt" } })
  fetch.mockResolvedValueOnce(jsonResponse({ error: { code: "validation_failed", message: "Please revise" } }, 422))
  fireEvent.click(submit)
  expect(await screen.findByRole("alert")).toHaveTextContent("Please revise")
  fireEvent.change(input, { target: { value: "Can I renew?" } })
  expect(screen.queryByRole("alert")).toBeNull()
  expect(submit).toBeEnabled()
  fireEvent.click(submit)
  await result
  expect(writes).toEqual([
    {
      path: "/api/v1/app/design_docs/42/comments",
      body: expect.objectContaining({ action_revision: "2-base", comment: expect.objectContaining({ body: "Can I renew?" }) })
    }
  ])
})

it("281 keeps a stale comment blocked even after the author edits its body", async () => {
  const { prepare, fetch, writes } = setup()
  const result = (await prepare(281)).execute()
  const input = await screen.findByRole("textbox", { name: "Comment" })
  const submit = screen.getByRole("button", { name: "Add comment" })
  fireEvent.change(input, { target: { value: "First attempt" } })
  fetch.mockResolvedValueOnce(jsonResponse({ error: { code: "revision_conflict", message: "Reopen the document" } }, 409))
  fireEvent.click(submit)
  await screen.findByRole("alert")
  fireEvent.change(input, { target: { value: "Different wording" } })
  expect(screen.getByRole("alert")).toHaveTextContent("Reopen the document")
  expect(submit).toBeDisabled()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(await result).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
})

it.each([
  [278, "/42", "design_doc"],
  [281, "/comments", "comment"],
  [283, "/suggestions", "suggestion"]
] as const)("saves %i against the displayed revision", async (id, suffix, key) => {
  const { prepare, writes } = setup()
  const result = (await prepare(id)).execute()
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "New wording" } })
  fireEvent.submit(screen.getByRole("textbox").closest("form")!)
  await result
  expect(writes).toContainEqual({
    path: expect.stringMatching(suffix + "$"),
    body: expect.objectContaining({ action_revision: "2-base", action_account: 1, [key]: expect.any(Object) })
  })
})

it.each([
  [282, "thread", "resolve"],
  [284, "suggestion", "accept"],
  [285, "suggestion", "reject"]
] as const)("binds %i to the focused record and requires review where applicable", async (id, kind, operation) => {
  const { prepare, writes } = setup({ type: "design_doc_" + kind, id: "42:9", revision: "2-base:stamp" })
  const action = await prepare(id)
  if (id !== 282) {
    expect(await action.execute()).toBeUndefined()
    expect(writes).toEqual([])
  }
  await action.execute(true)
  expect(writes[0]).toMatchObject({ path: "/api/v1/app/design_docs/42/" + kind + "s/9/" + operation, body: { record_revision: "stamp" } })
})

it("280 compares a historical version with the current Markdown", async () => {
  const { prepare } = setup()
  const result = (await prepare(280)).execute()
  expect(await screen.findByText("Earlier terms")).toBeTruthy()
  expect(screen.getByText(/Loan terms/)).toBeTruthy()
  fireEvent.click(screen.getByRole("button", { name: "Close" }))
  await result
})

it("286 updates the chosen optional columns", async () => {
  const { prepare, writes } = setup()
  const result = (await prepare(286)).execute()
  fireEvent.click(await screen.findByRole("checkbox", { name: "Owner" }))
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  await result
  expect(writes[0].body.preferences).toEqual({ visible_columns: ["owner"] })
})

it("287 copies a revision-bound section link and 290 downloads visible Markdown", async () => {
  const { prepare } = setup()
  const writeText = vi.fn()
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (this: HTMLAnchorElement) {
    expect(this.download).toBe("DOC-42.md")
  })
  const blob = vi.spyOn(URL, "createObjectURL").mockReturnValue("blob:doc")
  onTestFinished(() => {
    click.mockRestore()
    blob.mockRestore()
    Reflect.deleteProperty(navigator, "clipboard")
  })
  await (await prepare(287)).execute()
  expect(writeText).toHaveBeenCalledWith(expect.stringContaining("/design_docs/42?section=0&revision=2-base"))
  await (await prepare(290)).execute()
  expect(blob).toHaveBeenCalledWith(expect.objectContaining({ type: "text/markdown;charset=utf-8" }))
  expect(click).toHaveBeenCalled()
})

it.each([288, 289])("%i opens a reviewable chat request, never creates a Job directly", async (id) => {
  const { prepare, writes } = setup()
  const result = (await prepare(id)).execute()
  const dialog = within(await screen.findByRole("dialog"))
  expect(writes).toEqual([])
  if (id === 288) expect(dialog.getByRole("textbox")).toHaveProperty("value", expect.stringContaining("propose Jobs"))
  fireEvent.change(dialog.getByRole("combobox", { name: "Repository" }), { target: { value: "17" } })
  fireEvent.click(dialog.getByRole("button", { name: "Start chat" }))
  await waitFor(() => expect(writes[0]?.path).toBe("/api/v1/app/chats"))
  expect(writes[0].body.repository_id).toBe("17")
  expect(JSON.stringify(writes[0].body)).toContain(id === 288 ? "Loans [0, 18)" : "DOC-42")
  await result
})

it("278 sends a collaborator edit for owner review", async () => {
  const { prepare, writes } = setup(section, { ...doc, permissions: { can_write_canonical: false } })
  const result = (await prepare(278)).execute()
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "Draft for review" } })
  fireEvent.click(screen.getByRole("button", { name: "Suggest changes" }))
  await result
  expect(writes[0]).toMatchObject({
    path: "/api/v1/app/design_docs/42/suggestions",
    body: { suggestion: { original_markdown: doc.rendered_markdown, proposed_markdown: "Draft for review" } }
  })
})

it("dismisses an active comment form on disable without sending it", async () => {
  const { context, prepare, writes } = setup()
  const result = (await prepare(281)).execute()
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "Private draft" } })
  context.update({ ...scope, plugins: [] })
  await result
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("refuses a changed section before opening a proposal form", async () => {
  const { prepare, writes } = setup(section, { ...doc, canonical_revision: "revised" })
  await expect((await prepare(288)).execute()).rejects.toThrow()
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})
