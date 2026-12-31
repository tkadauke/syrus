import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { StrictMode } from "react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import type { NavigationClient } from "../../navigation/client"
import { postJson } from "../../api/client"
import { GoToLauncher } from "./GoToLauncher"
import { GoToDialog, type GoToDialogProps } from "./GoToDialog"
import { GoToExtensionsProvider, type GoToExtensions } from "./extensions"
import { goToShortcutEnabled, setGoToShortcutEnabled, useGoToShortcut } from "./shortcut"
import type { Manifest, Target } from "../../navigation/types"

function nav(id: string, title: string, url: string, extra: Partial<Target> = {}): Target {
  return { id: `page:${id}:sidebar`, owner: "core.navigation", title, url, category: "navigation", breadcrumbs: ["Workspace"], ...extra }
}

const targets = [nav("dashboard", "Dashboard", "/dashboard/jobs"), nav("repos", "Repositories", "/repositories"), nav("queue", "Landing queue", "/admin/queue")]

function setup(props: Partial<GoToDialogProps> = {}, extensions: GoToExtensions = {}) {
  const navigate = vi.fn()
  const onClose = vi.fn()
  const result = render(
    <GoToExtensionsProvider value={extensions}>
      <button type="button">outside</button>
      <GoToDialog navigate={navigate} onClose={onClose} open prefix="" targets={targets} {...props} />
    </GoToExtensionsProvider>
  )
  return { navigate, onClose, ...result }
}

vi.mock("../../api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../api/client")>()),
  postJson: vi.fn()
}))

afterEach(() => window.localStorage.clear())

describe("GoToDialog", () => {
  it("opens on All with a focused empty combobox and the first row selected", () => {
    setup()
    const input = screen.getByRole("combobox", { name: "Search destinations" })
    expect(input).toHaveFocus()
    expect(input).toHaveValue("")
    expect(screen.getByRole("button", { name: "All", pressed: true })).toBeInTheDocument()
    const options = screen.getAllByRole("option")
    expect(options[0]).toHaveAttribute("aria-selected", "true")
    expect(input).toHaveAttribute("aria-activedescendant", options[0].id)
    expect(screen.getByRole("group", { name: "Navigation" })).toBeInTheDocument()
  })

  it("filters locally and opens the canonical destination with the route prefix", () => {
    const { navigate, onClose } = setup({ prefix: "/app-shell" })
    const input = screen.getByRole("combobox")
    fireEvent.change(input, { target: { value: "queue" } })
    expect(screen.getAllByRole("option")).toHaveLength(1)
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).toHaveBeenCalledWith("/app-shell/admin/queue")
    expect(onClose).toHaveBeenCalled()
  })

  it("moves the active descendant with arrow keys and Enter opens that row", () => {
    const { navigate } = setup()
    const input = screen.getByRole("combobox")
    fireEvent.keyDown(input, { key: "ArrowDown" })
    expect(screen.getAllByRole("option")[1]).toHaveAttribute("aria-selected", "true")
    fireEvent.keyDown(input, { key: "ArrowUp" })
    fireEvent.keyDown(input, { key: "ArrowUp" })
    expect(screen.getAllByRole("option")[0]).toHaveAttribute("aria-selected", "true")
    fireEvent.keyDown(input, { key: "ArrowDown" })
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).toHaveBeenCalledWith("/repositories")
  })

  it("Cmd/Ctrl+Enter opens a new tab keeping prefix and anchor", () => {
    const open = vi.spyOn(window, "open").mockReturnValue(null)
    const { navigate } = setup({ prefix: "/app-shell", targets: [nav("docs", "Docs", "/docs", { deepLink: "/docs#intro" })] })
    fireEvent.keyDown(screen.getByRole("combobox"), { key: "Enter", ctrlKey: true })
    expect(open).toHaveBeenCalledWith("/app-shell/docs#intro", "_blank", "noopener,noreferrer")
    expect(navigate).not.toHaveBeenCalled()
    open.mockRestore()
  })

  it("keeps the query across tab clicks and Tab / Shift+Tab", async () => {
    setup()
    const input = screen.getByRole("combobox")
    fireEvent.change(input, { target: { value: "dash" } })
    fireEvent.click(screen.getByRole("button", { name: "Jobs" }))
    expect(input).toHaveValue("dash")
    expect(screen.getByRole("button", { name: "Jobs", pressed: true })).toBeInTheDocument()
    fireEvent.keyDown(input, { key: "Tab" })
    expect(screen.getByRole("button", { name: "Chats", pressed: true })).toBeInTheDocument()
    fireEvent.keyDown(input, { key: "Tab", shiftKey: true })
    expect(screen.getByRole("button", { name: "Jobs", pressed: true })).toBeInTheDocument()
    expect(input).toHaveValue("dash")
    await waitFor(() => expect(input).toHaveFocus())
  })

  it("announces counts and shows the empty state", () => {
    setup()
    expect(screen.getByRole("status")).toHaveTextContent("3 destinations")
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "zzzz" } })
    expect(screen.getByRole("status")).toHaveTextContent("0 destinations")
    expect(screen.getByText("No matching destinations")).toBeInTheDocument()
  })

  it("closes with Escape and the close button", () => {
    const { onClose } = setup()
    fireEvent.keyDown(document, { key: "Escape" })
    fireEvent.click(screen.getByRole("button", { name: "Close" }))
    expect(onClose).toHaveBeenCalledTimes(2)
  })

  it("renders favorites and recents slots, row tools and calls activation and visit hooks", () => {
    const onVisit = vi.fn()
    const onSelect = vi.fn()
    const favorite = nav("repos", "Repositories", "/repositories")
    const { navigate } = setup(
      {},
      {
        favorites: [favorite],
        recents: [targets[0]],
        rowTools: (target) => [{ id: "star", label: `Favorite ${target.title}`, icon: "★", onSelect }],
        onVisit
      }
    )
    expect(screen.getByText("Favorites")).toBeInTheDocument()
    expect(screen.getByText("Recent")).toBeInTheDocument()
    fireEvent.click(screen.getAllByRole("button", { name: "Favorite Repositories" })[0])
    expect(onSelect).toHaveBeenCalledWith(favorite)
    expect(navigate).not.toHaveBeenCalled()
    fireEvent.click(screen.getAllByRole("option")[0])
    expect(navigate).toHaveBeenCalledWith("/repositories")
    expect(onVisit).toHaveBeenCalledWith({ id: favorite.id, owner: favorite.owner, parentId: undefined }, true)
  })

  it("lets onActivate claim an activation without navigating", () => {
    const onActivate = vi.fn(() => false)
    const { navigate } = setup({}, { onActivate })
    fireEvent.keyDown(screen.getByRole("combobox"), { key: "Enter" })
    expect(onActivate).toHaveBeenCalledWith(targets[0], "same_tab")
    expect(navigate).not.toHaveBeenCalled()
  })

  it("F6 cycles focus through the input, row tools and the active tab", () => {
    setup({}, { rowTools: () => [{ id: "t", label: "Tool", icon: "T", onSelect: vi.fn() }] })
    const input = screen.getByRole("combobox")
    fireEvent.keyDown(input, { key: "F6" })
    expect(screen.getAllByRole("button", { name: "Tool" })[0]).toHaveFocus()
    fireEvent.keyDown(document.activeElement as Element, { key: "F6" })
    expect(screen.getByRole("button", { name: "All" })).toHaveFocus()
    fireEvent.keyDown(document.activeElement as Element, { key: "F6" })
    expect(input).toHaveFocus()
  })

  it("lets a custom result renderer replace the default row body", () => {
    setup({}, { renderResult: (target) => (target.title === "Dashboard" ? <span>custom {target.title}</span> : null) })
    expect(screen.getByText("custom Dashboard")).toBeInTheDocument()
    expect(screen.getByText("Repositories")).toBeInTheDocument()
  })

  it("uses a plugin-supplied ranking hook", () => {
    setup({}, { rank: (rows) => rows.filter((row) => row.title === "Repositories") })
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "anything" } })
    expect(screen.getAllByRole("option").map((option) => option.textContent)).toEqual([expect.stringContaining("Repositories")])
  })

  it("keeps / and Cmd/Ctrl+K inside the dialog and restores focus on close", () => {
    const seen = vi.fn()
    window.addEventListener("keydown", seen)
    const { rerender } = render(
      <GoToExtensionsProvider value={{}}>
        <button type="button">outside</button>
        <GoToDialog navigate={vi.fn()} onClose={vi.fn()} open={false} prefix="" targets={targets} />
      </GoToExtensionsProvider>
    )
    screen.getByRole("button", { name: "outside" }).focus()
    rerender(
      <GoToExtensionsProvider value={{}}>
        <button type="button">outside</button>
        <GoToDialog navigate={vi.fn()} onClose={vi.fn()} open prefix="" targets={targets} />
      </GoToExtensionsProvider>
    )
    fireEvent.keyDown(screen.getByRole("button", { name: "All" }), { key: "/" })
    fireEvent.keyDown(screen.getByRole("button", { name: "All" }), { key: "k", ctrlKey: true })
    window.removeEventListener("keydown", seen)
    expect(seen).not.toHaveBeenCalled()
    rerender(
      <GoToExtensionsProvider value={{}}>
        <button type="button">outside</button>
        <GoToDialog navigate={vi.fn()} onClose={vi.fn()} open={false} prefix="" targets={targets} />
      </GoToExtensionsProvider>
    )
    expect(screen.getByRole("button", { name: "outside" })).toHaveFocus()
  })

  it("returns and opens a provider result when the launcher mounts under StrictMode", async () => {
    vi.mocked(postJson).mockResolvedValue({
      scope: "user-a",
      failed: false,
      targets: [{ id: "entity:library.book:1", owner: "library.books", title: "Remote Book", category: "navigation", url: "/books/1" }]
    })
    const navigate = vi.fn()
    const manifest: Manifest = {
      scope: "user-a",
      tabs: [],
      providers: [
        {
          id: "library.books",
          plugin: "library",
          categories: ["navigation"],
          minQueryLength: 2,
          order: 1,
          owns: ["entity:library.book"],
          routes: ["/books/:id"]
        }
      ]
    }
    render(
      <StrictMode>
        <QueryClientProvider client={new QueryClient()}>
          <GoToLauncher
            admin={false}
            featureFlags={{}}
            manifest={manifest}
            navigate={navigate}
            onOpenChange={vi.fn()}
            open
            pathname="/dashboard"
            prefix=""
            sidebarItems={[]}
            sidebarPages={[]}
          />
        </QueryClientProvider>
      </StrictMode>
    )
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "remote" } })
    const row = await screen.findByRole("option", {}, { timeout: 3000 })
    expect(row).toHaveTextContent("Remote Book")
    fireEvent.click(row)
    expect(navigate).toHaveBeenCalledWith("/books/1")
  })

  it("re-scopes searches when the route changes while the dialog stays open", async () => {
    vi.mocked(postJson).mockResolvedValue({ scope: "user-a", failed: false, targets: [] })
    const manifest: Manifest = {
      scope: "user-a",
      tabs: [],
      providers: [
        {
          id: "library.books",
          plugin: "library",
          categories: ["navigation"],
          minQueryLength: 2,
          order: 1,
          owns: ["entity:library.book"],
          routes: ["/books/:id"]
        }
      ]
    }
    const launcher = (pathname: string) => (
      <QueryClientProvider client={new QueryClient()}>
        <GoToLauncher
          admin={false}
          featureFlags={{}}
          manifest={manifest}
          navigate={vi.fn()}
          onOpenChange={vi.fn()}
          open
          pathname={pathname}
          prefix=""
          sidebarItems={[]}
          sidebarPages={[]}
        />
      </QueryClientProvider>
    )
    const { rerender } = render(launcher("/repositories/1/jobs"))
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "remote" } })
    await waitFor(() => expect(postJson).toHaveBeenCalled())
    const sentRepository = () => vi.mocked(postJson).mock.calls.map((call) => (call[1] as { repositoryId?: number }).repositoryId)
    await waitFor(() => expect(sentRepository()).toContain(1))
    rerender(launcher("/repositories/2/jobs"))
    await waitFor(() => expect(sentRepository()).toContain(2))
  })

  it("wraps Tab from the visible opt-out back into the dialog at narrow width", () => {
    setup()
    const optOut = screen.getByRole("button", { name: "Turn off Go to shortcuts" })
    expect(optOut.closest("[class*='max-[620px]:hidden']")).toBeNull()
    optOut.focus()
    fireEvent.keyDown(optOut, { key: "Tab" })
    const dialog = screen.getByRole("dialog")
    expect(dialog).toContainElement(document.activeElement as HTMLElement)
    expect(document.activeElement).not.toBe(optOut)
    expect(document.activeElement).toBe(screen.getByRole("combobox"))
  })

  it("keeps the search bar, tab row and footer from shrinking so only the list scrolls", () => {
    setup()
    // jsdom has no layout engine; in a browser a max-height panel squeezed the
    // overflow-x:auto tab row to ~11px and clipped the tab labels.
    const tabs = screen.getByRole("group", { name: "Destination types" })
    const bar = screen.getByRole("combobox").parentElement as HTMLElement
    const footer = screen.getByRole("button", { name: "Turn off Go to shortcuts" }).parentElement as HTMLElement
    for (const el of [tabs, bar, footer]) expect(el.classList.contains("shrink-0")).toBe(true)
    expect(screen.getByRole("listbox").classList.contains("shrink-0")).toBe(false)
  })

  it("persists the shortcut opt-out from the footer", () => {
    setup()
    fireEvent.click(screen.getByRole("button", { name: "Turn off Go to shortcuts" }))
    expect(goToShortcutEnabled()).toBe(false)
    expect(screen.getByRole("button", { name: "Turn on Go to shortcuts" })).toBeInTheDocument()
  })
})

function ShortcutProbe({ onOpen, enabled = true }: { onOpen: () => void; enabled?: boolean }) {
  useGoToShortcut(onOpen, enabled)
  return (
    <div>
      <input aria-label="field" />
      <div className="xterm" tabIndex={0} data-testid="terminal" />
      <div className="cm-editor" tabIndex={0} data-testid="editor" />
      <div contentEditable suppressContentEditableWarning data-testid="rich" />
    </div>
  )
}

describe("useGoToShortcut", () => {
  it("opens on an unmodified g on the page", () => {
    const onOpen = vi.fn()
    render(<ShortcutProbe onOpen={onOpen} />)
    fireEvent.keyDown(document.body, { key: "g" })
    expect(onOpen).toHaveBeenCalledTimes(1)
  })

  it("ignores modified keys, repeats, IME composition, typing, terminals and editors", () => {
    const onOpen = vi.fn()
    render(<ShortcutProbe onOpen={onOpen} />)
    fireEvent.keyDown(document.body, { key: "g", ctrlKey: true })
    fireEvent.keyDown(document.body, { key: "g", metaKey: true })
    fireEvent.keyDown(document.body, { key: "g", altKey: true })
    fireEvent.keyDown(document.body, { key: "G", shiftKey: true })
    fireEvent.keyDown(document.body, { key: "g", repeat: true })
    fireEvent.keyDown(document.body, { key: "g", isComposing: true })
    fireEvent.keyDown(screen.getByLabelText("field"), { key: "g" })
    fireEvent.keyDown(screen.getByTestId("terminal"), { key: "g" })
    fireEvent.keyDown(screen.getByTestId("editor"), { key: "g" })
    fireEvent.keyDown(screen.getByTestId("rich"), { key: "g" })
    expect(onOpen).not.toHaveBeenCalled()
  })

  it("ignores g while another modal is open and when opted out", () => {
    const onOpen = vi.fn()
    const { rerender } = render(<ShortcutProbe onOpen={onOpen} />)
    const modal = document.createElement("div")
    modal.setAttribute("aria-modal", "true")
    document.body.append(modal)
    fireEvent.keyDown(document.body, { key: "g" })
    modal.remove()
    rerender(<ShortcutProbe enabled={false} onOpen={onOpen} />)
    fireEvent.keyDown(document.body, { key: "g" })
    expect(onOpen).not.toHaveBeenCalled()
    setGoToShortcutEnabled(false)
    expect(goToShortcutEnabled()).toBe(false)
  })
})
