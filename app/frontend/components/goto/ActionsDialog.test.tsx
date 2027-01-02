import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { useState } from "react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { ActionScope } from "../../actions/ActionScope"
import { actionHarness, book, fixtureCommand, scope } from "../../actions/testing"
import { adapter, type Provider } from "../../actions/types"
import { ActionsDialog } from "./ActionsDialog"
import { GoToLauncher } from "./GoToLauncher"
import { ActionsTrigger } from "./GoToTrigger"

function Launcher() {
  const [mode, setMode] = useState<string | null>()
  return (
    <>
      <ActionsTrigger onOpen={() => setMode("")} shortcut=">" />
      <GoToLauncher
        open={mode !== undefined}
        onOpenChange={(open) => setMode(open ? null : undefined)}
        actionsQuery={mode}
        onActions={setMode}
        prefix=""
        pathname="/"
        navigate={vi.fn()}
        manifest={null}
        admin={false}
        sidebarItems={[]}
        sidebarPages={[]}
        featureFlags={{}}
      />
    </>
  )
}

function launch(plugins: string[] = []) {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: plugins } }}>
          <Launcher />
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

const field = () => screen.getByRole("combobox")
const type = (value: string) => fireEvent.change(field(), { target: { value } })
const key = (key: string) => fireEvent.keyDown(field(), { key })
const option = (name: RegExp) => screen.findByRole("option", { name })

it("discovers 7 and 702 through the signed-in launcher and switches without navigation", async () => {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  expect(await harness.search("open actions")).toEqual([])
  launch()
  const trigger = screen.getByRole("button", { name: "Open Actions" })
  trigger.focus()
  fireEvent.click(trigger)
  expect(field()).toHaveFocus()
  expect((await harness.search("workspace command")).some((row) => row.inventory.includes(7))).toBe(true)
  expect((await harness.search("quick destinations")).some((row) => row.inventory.includes(702))).toBe(true)
  key("Tab")
  expect(screen.getByRole("button", { name: "In context", pressed: true })).toBeVisible()
  key("Tab")
  expect(screen.getByRole("button", { name: "Global", pressed: true })).toBeVisible()
  type("open actions")
  fireEvent.click(await option(/Open Actions/))
  await waitFor(() => expect(field()).toHaveValue(""))
  type("quick navigation")
  await option(/Switch to Go to/)
  key("Enter")
  await waitFor(() => expect(field()).toHaveAccessibleName("Search destinations"))
  type(">switch")
  expect(field()).toHaveValue("switch")
  type("")
  key("Backspace")
  expect(field()).toHaveAccessibleName("Search destinations")
  key("Escape")
  expect(trigger).toHaveFocus()
})

it("uses the produced character across layouts and respects editing, modality, IME and modifiers", async () => {
  launch()
  const { container } = render(
    <>
      <textarea />
      <div className="xterm" />
      <dialog open />
    </>
  )
  fireEvent.keyDown(window, { key: ">" })
  expect(screen.queryByRole("combobox")).toBeNull()
  container.querySelector("dialog")!.removeAttribute("open")
  for (const target of container.querySelectorAll("textarea,.xterm")) fireEvent.keyDown(target, { key: ">" })
  for (const modifiers of [
    { repeat: true },
    { isComposing: true },
    { ctrlKey: true },
    { altKey: true },
    { metaKey: true },
    { key: ".", code: "Period", shiftKey: true }
  ])
    fireEvent.keyDown(window, { key: ">", ...modifiers })
  expect(screen.queryByRole("combobox")).toBeNull()
  fireEvent.keyDown(window, { key: ">", code: "IntlBackslash", shiftKey: true })
  await option(/Switch to Go to/)
  key("Escape")
  fireEvent.keyDown(window, { key: "g" })
  expect(field()).toHaveAccessibleName("Search destinations")
})

function setup(provider: Provider) {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const onClose = vi.fn()
  const onNotice = vi.fn()
  render(
    <QueryClientProvider client={new QueryClient()}>
      <ActionsDialog store={harness.context} initialQuery="" recent={[]} onRecent={vi.fn()} onClose={onClose} onNotice={onNotice} onGoTo={vi.fn()} />
    </QueryClientProvider>
  )
  return { ...harness, onClose, onNotice }
}

it("restores picker queries, requires review of the exact choice and values, and submits once", async () => {
  const run = vi.fn(async () => ({ status: "completed" as const, message: "Renewed" }))
  const { onNotice } = setup({
    source: "browser",
    commands: () => [
      fixtureCommand({
        target: "explicit",
        flow: "form-confirmation",
        fields: [{ key: "days", label: "Days", type: "number" }],
        consequence: "Extends the loan",
        prepare: adapter((value) => value, run)
      })
    ],
    lookup: async () => [{ ...book, id: "8", label: "Atlas" }]
  })
  type("library extend")
  fireEvent.click(await option(/Choose a target/))
  type("atl")
  fireEvent.click(await option(/Atlas.*BOOK-8/))
  fireEvent.change(screen.getByRole("spinbutton"), { target: { value: "3" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  expect(screen.getByText("Extends the loan")).toBeVisible()
  expect(screen.getByText("BOOK-8")).toBeVisible()
  expect(run).not.toHaveBeenCalled()
  fireEvent.keyDown(document, { key: "Escape" })
  expect(screen.getByRole("spinbutton")).toHaveValue(3)
  fireEvent.keyDown(document, { key: "Escape" })
  expect(field()).toHaveValue("atl")
  type("")
  key("Backspace")
  expect(field()).toHaveValue("library extend")
  key("Enter")
  fireEvent.click(await option(/Atlas/))
  fireEvent.change(screen.getByRole("spinbutton"), { target: { value: "4" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  const confirm = screen.getByRole("button", { name: "Confirm" })
  fireEvent.click(confirm)
  fireEvent.click(confirm)
  await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Renewed"))
  expect(run.mock.calls).toEqual([[expect.objectContaining({ targets: [expect.objectContaining({ id: "8" })] }), { days: 4 }]])
})

it("revokes a pending review on selection changes and removes disabled plugins", async () => {
  const run = vi.fn()
  const { context } = setup({ source: "browser", commands: () => [fixtureCommand({ prepare: adapter(() => null, run) })] })
  fireEvent.click(await option(/Renew loan/))
  expect(screen.getByRole("button", { name: "Confirm" })).toBeVisible()
  act(() => {
    context.publish({ current: { ...book, revision: "2" } })
  })
  expect(screen.queryByRole("button", { name: "Confirm" })).toBeNull()
  expect(screen.getByRole("alert")).toBeVisible()
  await option(/Renew loan/)
  act(() => context.update({ ...scope, plugins: [] }))
  expect(await screen.findByText("No matches")).toBeVisible()
  expect(run).not.toHaveBeenCalled()
})

it("hides denied commands, explains blocks, and opens protected workflows without gathering input", async () => {
  const handoff = vi.fn(async () => ({ status: "handoff" as const }))
  const { onClose } = setup({
    source: "browser",
    commands: () => [
      fixtureCommand({ eligible: () => "On hold" }),
      fixtureCommand({ key: "hidden", label: "Private", eligible: () => false }),
      { ...fixtureCommand({ key: "access", label: "Access", target: "global" }), flow: "protected", handoff }
    ]
  })
  expect(await option(/On hold/)).toHaveAttribute("aria-disabled", "true")
  key("Enter")
  expect(screen.getByRole("alert")).toHaveTextContent("On hold")
  expect(screen.queryByText("Private")).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Global" }))
  fireEvent.click(await option(/Access/))
  await waitFor(() => expect(onClose).toHaveBeenCalled())
  expect(handoff).toHaveBeenCalledWith(expect.objectContaining({ targets: [] }))
})

it("keeps the chosen command active across async matches and reports an owner conflict without retrying", async () => {
  const { ApiError } = await import("../../api/client")
  const run = vi.fn(async () => {
    throw new ApiError("conflict", { status: 409 })
  })
  const { onClose } = setup({
    source: "browser",
    commands: () => [fixtureCommand({ key: "first", label: "Loan history" }), fixtureCommand({ flow: "direct", prepare: adapter(() => null, run) })]
  })
  await option(/Loan history/)
  key("ArrowDown")
  type("loan")
  expect(await option(/Renew loan/)).toHaveAttribute("aria-selected", "true")
  key("Enter")
  expect(await screen.findByRole("alert")).toHaveTextContent(/context changed/)
  await option(/Loan history/)
  expect(run).toHaveBeenCalledTimes(1)
  expect(onClose).not.toHaveBeenCalled()
})

it("supports an explicit picker and discards a late reply after cancellation", async () => {
  let resolve!: () => void
  const late = new Promise<Array<typeof book & { label: string }>>((done) => {
    resolve = () => done([{ ...book, label: "Late" }])
  })
  const run = vi.fn(async () => ({ status: "completed" as const }))
  const { onClose } = setup({
    source: "browser",
    commands: () => [fixtureCommand({ target: "explicit", flow: "picker", prepare: adapter(() => null, run) })],
    lookup: async (_, query) => (query ? late : [{ ...book, label: "Atlas" }])
  })
  fireEvent.click(await option(/Renew loan/))
  await option(/Atlas/)
  type("late")
  expect(screen.getByRole("listbox")).toHaveAttribute("aria-busy", "true")
  key("Escape")
  await act(async () => resolve())
  expect(screen.queryByText("Late")).toBeNull()
  key("Enter")
  await option(/Atlas/)
  key("Enter")
  await waitFor(() => expect(onClose).toHaveBeenCalled())
  expect(run).toHaveBeenCalledWith(expect.objectContaining({ targets: [expect.objectContaining(book)] }), null)
})

it("shows all selected identities and drops a cancelled confirmation without effects", async () => {
  const run = vi.fn()
  const { context } = setup({ source: "browser", commands: () => [fixtureCommand({ target: "selection", prepare: adapter(() => null, run) })] })
  act(() => {
    context.publish({ selection: [book, { ...book, id: "2" }] })
  })
  type("renew")
  fireEvent.click(await option(/BOOK-1, BOOK-2/))
  expect(screen.getByText("BOOK-1, BOOK-2")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(field()).toHaveValue("renew")
  expect(field()).toHaveFocus()
  expect(run).not.toHaveBeenCalled()
})

it("passes standalone form choices to the owner and keeps invalid details editable", async () => {
  const run = vi.fn(async () => ({ status: "completed" as const }))
  setup({
    source: "browser",
    commands: () => [
      fixtureCommand({
        flow: "form",
        fields: [
          {
            key: "edition",
            label: "Edition",
            options: [
              { value: "new", label: "New" },
              { value: "old", label: "Old" }
            ]
          }
        ],
        prepare: adapter((data) => {
          if ((data as { edition: string }).edition !== "new") throw new TypeError()
          return data
        }, run)
      })
    ]
  })
  fireEvent.click(await option(/Renew loan/))
  type("old")
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  expect(screen.getByRole("alert")).toBeVisible()
  expect(field()).toHaveValue("old")
  type("new")
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  await waitFor(() => expect(run).toHaveBeenCalledWith(expect.objectContaining({ targets: [book] }), { edition: "new" }))
})

it("lists successful actions under Recent only while the owner remains available", async () => {
  const harness = actionHarness({ source: "browser", commands: () => [fixtureCommand({ target: "global", flow: "direct" })] })
  onTestFinished(harness.dispose)
  launch(scope.plugins.slice())
  fireEvent.keyDown(window, { key: ">" })
  fireEvent.click(await option(/Renew loan/))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  fireEvent.keyDown(window, { key: ">" })
  fireEvent.click(screen.getByRole("button", { name: "Recent" }))
  expect(await option(/Renew loan/)).toBeVisible()
  act(() => harness.dispose())
  expect(await screen.findByText("No matches")).toBeVisible()
})
