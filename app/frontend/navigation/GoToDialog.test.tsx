import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { useState } from "react"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { I18nextProvider } from "react-i18next"
import { ShortcutsProvider } from "../contexts/ShortcutsContext"
import i18n from "../i18n"
import { GoToDialog, type GoToDialogProps } from "./GoToDialog"
import type { LocalTarget } from "./sidebarAdapter"
import { standardCategories, type Tab, type Target } from "./types"

const nav = (id: string, title: string, url: string, over: Partial<LocalTarget> = {}): LocalTarget => ({
  id: `page:${id}:global`,
  owner: "navigation.shell",
  title,
  url,
  category: "navigation",
  breadcrumbs: ["Workspace"],
  ...over
})

const navigation = [
  nav("dashboard", "Dashboard", "/dashboard/jobs"),
  nav("repos", "Repositories", "/repositories"),
  nav("queue", "Landing queue", "/admin/queue", { breadcrumbs: ["Admin"] })
]
const tabs: Tab[] = standardCategories.map((id, order) => ({ id, order, labelKey: `nav:go_to.${id}` }))

function Harness(props: Partial<GoToDialogProps>) {
  const [open, setOpen] = useState(false)
  return (
    <>
      <button onClick={() => setOpen(true)}>trigger</button>
      <GoToDialog
        navigation={navigation}
        onActivate={vi.fn()}
        onClose={() => setOpen(false)}
        onShortcutEnabledChange={vi.fn()}
        open={open}
        shortcutEnabled
        tabs={tabs}
        {...props}
      />
    </>
  )
}

function renderDialog(props: Partial<GoToDialogProps> = {}) {
  return render(
    <I18nextProvider i18n={i18n}>
      <ShortcutsProvider>
        <Harness {...props} />
      </ShortcutsProvider>
    </I18nextProvider>
  )
}

async function openDialog() {
  screen.getByText("trigger").focus()
  fireEvent.click(screen.getByText("trigger"))
  return screen.findByRole("combobox")
}

const press = (key: string, init: KeyboardEventInit = {}) => fireEvent.keyDown(document.activeElement ?? document.body, { key, ...init })
const type = (value: string) => fireEvent.change(screen.getByRole("combobox"), { target: { value } })

describe("GoToDialog", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  it("opens on a fresh focused combobox with the first row selected on All", async () => {
    renderDialog()
    const input = await openDialog()
    expect(input).toHaveFocus()
    expect(input).toHaveValue("")
    expect(screen.getByRole("button", { name: "All" })).toHaveAttribute("aria-pressed", "true")
    const options = screen.getAllByRole("option")
    expect(options.map((option) => option.getAttribute("aria-selected"))).toEqual(["true", "false", "false"])
    expect(input).toHaveAttribute("aria-activedescendant", options[0].id)
    expect(screen.getByRole("status")).toHaveTextContent("3 destinations")
  })

  it("moves with the arrow keys over rows only and activates with Enter", async () => {
    const onActivate = vi.fn()
    renderDialog({ onActivate })
    const input = await openDialog()
    press("ArrowDown")
    press("ArrowDown")
    expect(screen.getAllByRole("option")[2]).toHaveAttribute("aria-selected", "true")
    press("ArrowDown")
    expect(screen.getAllByRole("option")[2]).toHaveAttribute("aria-selected", "true")
    press("Enter")
    expect(onActivate).toHaveBeenCalledWith(expect.objectContaining({ url: "/admin/queue" }), { newTab: false })
    expect(input).toBeDefined()
  })

  it("opens in a new tab with Ctrl+Enter and on modified click", async () => {
    const onActivate = vi.fn()
    renderDialog({ onActivate })
    await openDialog()
    press("Enter", { ctrlKey: true })
    expect(onActivate).toHaveBeenLastCalledWith(expect.objectContaining({ url: "/dashboard/jobs" }), { newTab: true })
    fireEvent.click(screen.getByRole("option", { name: /Repositories/ }), { metaKey: true })
    expect(onActivate).toHaveBeenLastCalledWith(expect.objectContaining({ url: "/repositories" }), { newTab: true })
  })

  it("filters locally, selects the best match and shows an empty state", async () => {
    renderDialog()
    await openDialog()
    type("queue")
    const options = screen.getAllByRole("option")
    expect(options).toHaveLength(1)
    expect(within(options[0]).getAllByText("Admin").length).toBeGreaterThan(0)
    type("queuezzzz")
    expect(screen.queryAllByRole("option")).toHaveLength(0)
    expect(screen.getAllByText("No matching destinations").length).toBeGreaterThan(0)
  })

  it("keeps the query across tab clicks and Tab / Shift+Tab, and keeps focus in the input", async () => {
    renderDialog()
    const input = await openDialog()
    type("dash")
    press("Tab")
    expect(screen.getByRole("button", { name: "Navigation" })).toHaveAttribute("aria-pressed", "true")
    expect(input).toHaveValue("dash")
    expect(input).toHaveFocus()
    press("Tab", { shiftKey: true })
    press("Tab", { shiftKey: true })
    expect(screen.getByRole("button", { name: "Chats" })).toHaveAttribute("aria-pressed", "true")
    fireEvent.click(screen.getByRole("button", { name: "All" }))
    expect(input).toHaveValue("dash")
    expect(input).toHaveFocus()
  })

  it("closes on Escape and restores focus to the trigger", async () => {
    renderDialog()
    await openDialog()
    press("Escape")
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    expect(screen.getByText("trigger")).toHaveFocus()
  })

  it("reaches row tools and tabs with F6 and runs the tool without activating the row", async () => {
    const onActivate = vi.fn()
    const onSelect = vi.fn()
    renderDialog({
      onActivate,
      hooks: { rowTools: (target: Target) => [{ id: "pin", label: `Pin ${target.title}`, icon: <span>*</span>, onSelect }] }
    })
    const input = await openDialog()
    press("F6")
    expect(screen.getByRole("button", { name: "All" })).toHaveFocus()
    press("F6")
    expect(screen.getByRole("button", { name: "Pin Dashboard" })).toHaveFocus()
    fireEvent.click(document.activeElement as HTMLElement)
    expect(onSelect).toHaveBeenCalledWith(expect.objectContaining({ title: "Dashboard" }))
    expect(onActivate).not.toHaveBeenCalled()
    press("F6")
    expect(input).toHaveFocus()
  })

  it("renders favorite and recent slots, deduplicated, only while the query is empty", async () => {
    renderDialog({ hooks: { favorites: [navigation[1]], recents: [navigation[1], navigation[2]] } })
    await openDialog()
    const groups = screen.getAllByRole("group").filter((group) => group.getAttribute("aria-labelledby"))
    expect(groups.map((group) => within(group).getAllByRole("option").length)).toEqual([1, 1, 1])
    type("repo")
    expect(screen.getAllByRole("option")).toHaveLength(1)
  })

  it("lets the shortcut be turned off from the dialog", async () => {
    const onShortcutEnabledChange = vi.fn()
    renderDialog({ onShortcutEnabledChange })
    await openDialog()
    fireEvent.click(screen.getByRole("button", { name: "Turn off G shortcut" }))
    expect(onShortcutEnabledChange).toHaveBeenCalledWith(false)
  })

  it("merges live provider results for a tab and ignores stale ones", async () => {
    const job: Target = { id: "entity:job:7", owner: "jobs.core", title: "Fix the queue", url: "/jobs/7", category: "jobs", slug: "JOB-7" }
    const search = vi.fn().mockResolvedValue([job])
    renderDialog({ client: { search } as unknown as GoToDialogProps["client"] })
    await openDialog()
    fireEvent.click(screen.getByRole("button", { name: "Jobs" }))
    type("queue")
    expect(await screen.findByText("JOB-7")).toBeInTheDocument()
    expect(search).toHaveBeenLastCalledWith("queue", expect.objectContaining({ category: "jobs" }))
    expect(screen.queryByText("Landing queue")).toBeNull()
  })
})
