import { act, fireEvent, render, screen } from "@testing-library/react"
import { useRef, type ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { ActionScope, useActionPublisher } from "../actions/ActionScope"
import { book } from "../actions/testing"
import { ShortcutsProvider } from "../contexts/ShortcutsContext"
import {
  assertShortcutCatalog,
  registerShortcutCatalog,
  ShortcutKeycap,
  ShortcutLayer,
  ShortcutPreferencesSlot,
  useContextualMenu,
  useCopyTarget,
  useGlobalShortcuts,
  useParentShortcuts,
  useRegionCycle,
  useShortcut,
  useShortcutBinding,
  useShortcutBindings,
  useShortcutCatalog,
  useShortcutFocus,
  useShortcutRegion,
  type ShortcutBinding
} from "./index"
import { fixtureShortcut } from "./testing"

function Bind({ items }: { items: ShortcutBinding[] }) {
  useShortcutBindings(items)
  return null
}

function Snapshots() {
  const local = useParentShortcuts()
  const global = useGlobalShortcuts()
  return (
    <>
      <div>{local.map((item) => item.label).join(",")}</div>
      <div>{global.map((item) => item.label).join(",")}</div>
    </>
  )
}

it("resolves the focused owner before checking availability and keeps live parent help isolated", () => {
  const calls: string[] = []
  function Page({ enabled, help }: { enabled: boolean; help: boolean }) {
    const root = useRef<HTMLDivElement>(null)
    useShortcutBindings(
      (["global", "route", "panel", "collection", "widget"] as const).map((scope) =>
        fixtureShortcut({
          id: scope,
          scope,
          label: scope,
          root: scope === "widget" ? root : undefined,
          available: scope !== "widget" || enabled,
          run: () => calls.push(scope)
        })
      )
    )
    return (
      <>
        <div ref={root} tabIndex={0}>
          Reader
        </div>
        {help && (
          <ShortcutLayer displayShortcutsFromParent>
            <input aria-label="Help" />
          </ShortcutLayer>
        )}
        <Snapshots />
      </>
    )
  }
  const view = (enabled: boolean, help = false) => (
    <ShortcutsProvider>
      <Page enabled={enabled} help={help} />
    </ShortcutsProvider>
  )
  const { rerender } = render(view(false))
  fireEvent.keyDown(window, { key: "o" })
  const reader = screen.getByText("Reader")
  act(() => reader.focus())
  fireEvent.keyDown(reader, { key: "o" })
  expect(calls).toEqual(["collection"])
  rerender(view(true))
  fireEvent.keyDown(reader, { key: "o" })
  rerender(view(true, true))
  act(() => screen.getByRole("textbox").focus())
  expect(screen.getByText("widget")).toBeVisible()
  expect(screen.getByText("global")).toBeVisible()
  fireEvent.keyDown(window, { key: "o" })
  rerender(view(false, true))
  expect(screen.queryByText("widget")).toBeNull()
  expect(calls).toEqual(["collection", "widget"])
})

it("rejects collisions and reserved page keys, including normalized modifiers", () => {
  const item = fixtureShortcut({ defaultCombo: "shift+alt+x" })
  expect(() => assertShortcutCatalog([item, { ...item, id: "edit", defaultCombo: "Alt+Shift+X" }])).toThrow(/Ambiguous/)
  for (const defaultCombo of ["g", "?", ">", "c", "shift+j", "shift+e", "shift+c"]) {
    expect(() => assertShortcutCatalog([fixtureShortcut({ defaultCombo })])).toThrow(/Reserved/)
  }
})

it("preserves native controls, composed editor paths, selection, IME, AltGraph and prevented events", () => {
  const run = vi.fn()
  render(
    <ShortcutsProvider>
      <Bind items={[fixtureShortcut({ run })]} />
      <input />
      <select />
      <button type="button">Save</button>
      <a href="/read">Link</a>
      <div contentEditable suppressContentEditableWarning>
        <span>Editable</span>
      </div>
      <div className="xterm">Terminal</div>
      <div data-shortcuts="off">Guest</div>
      <div>Host</div>
    </ShortcutsProvider>
  )
  const shadow = screen.getByText("Host").attachShadow({ mode: "open" })
  const input = shadow.appendChild(document.createElement("input"))
  for (const target of [
    input,
    ...["button", "link", "combobox", "textbox"].map((role) => screen.getByRole(role)),
    ...["Editable", "Terminal", "Guest"].map((label) => screen.getByText(label))
  ]) {
    expect(fireEvent.keyDown(target, { key: "o", composed: true })).toBe(true)
  }
  for (const init of [{ isComposing: true }, { keyCode: 229 }, { repeat: true }, { metaKey: true }, { shiftKey: true }, { altKey: true }, { ctrlKey: true }]) {
    fireEvent.keyDown(window, { key: "o", ...init })
  }
  const prevented = new KeyboardEvent("keydown", { key: "o", cancelable: true })
  prevented.preventDefault()
  fireEvent(window, prevented)
  const altGraph = new KeyboardEvent("keydown", { key: "o" })
  vi.spyOn(altGraph, "getModifierState").mockImplementation((key) => key === "AltGraph")
  fireEvent(window, altGraph)
  const selection = window.getSelection()!
  selection.selectAllChildren(screen.getByText("Link"))
  fireEvent.keyDown(window, { key: "o" })
  selection.removeAllRanges()
  expect(run).not.toHaveBeenCalled()
  fireEvent.keyDown(window, { key: "o" })
  expect(run).toHaveBeenCalledOnce()
})

it("matches only platform Mod, actual punctuation and physical favorite digits", () => {
  const calls: string[] = []
  const items = ["mod+enter", ">", "?", "ctrl+shift+digit2"].map((defaultCombo) =>
    fixtureShortcut({ id: defaultCombo, scope: "global", defaultCombo, run: () => calls.push(defaultCombo) })
  )
  render(
    <ShortcutsProvider>
      <Bind items={items} />
    </ShortcutsProvider>
  )
  for (const platform of ["MacIntel", "Linux"]) {
    vi.spyOn(navigator, "platform", "get").mockReturnValue(platform)
    for (const modifiers of [{ ctrlKey: true }, { metaKey: true }, { ctrlKey: true, metaKey: true }]) {
      fireEvent.keyDown(window, { key: "Enter", ...modifiers })
    }
    vi.restoreAllMocks()
  }
  for (const key of [".", "/", ">", "?"]) fireEvent.keyDown(window, { key, shiftKey: true })
  for (const code of ["Digit2", "Numpad2"]) fireEvent.keyDown(window, { key: "@", code, ctrlKey: true, shiftKey: true })
  expect(calls).toEqual(["mod+enter", "mod+enter", ">", "?", "ctrl+shift+digit2"])
})

function Session({ children, plugins = [], admin = false }: { children: ReactNode; plugins?: string[]; admin?: boolean }) {
  return (
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin, locale: "en" }, app: { enabled_plugins: plugins } }}>
        <ShortcutsProvider>{children}</ShortcutsProvider>
      </ActionScope>
    </MemoryRouter>
  )
}

it("invalidates focused revisions and eligibility for both help and dispatch", () => {
  const run = vi.fn()
  function Reader({ revision, selected }: { revision: string; selected: boolean }) {
    useActionPublisher({ focus: { ...book, revision }, selection: selected ? [book] : [] })
    useShortcutBinding(fixtureShortcut({ run, target: book, eligible: (context) => context.selection.length > 0 || "Select a book" }))
    return <Snapshots />
  }
  const view = (revision: string, selected: boolean) => (
    <Session>
      <Reader revision={revision} selected={selected} />
    </Session>
  )
  const { rerender } = render(view("1", true))
  expect(screen.getByText("Open book")).toBeVisible()
  fireEvent.keyDown(window, { key: "o" })
  for (const [revision, selected] of [
    ["2", true],
    ["1", false]
  ] as const) {
    rerender(view(revision, selected))
    expect(screen.queryByText("Open book")).toBeNull()
    fireEvent.keyDown(window, { key: "o" })
  }
  expect(run).toHaveBeenCalledOnce()
})

it("loads enabled contributions only on demand and drops removed or disabled plugins", async () => {
  const loader = vi.fn(async () => ({ default: () => [fixtureShortcut()] }))
  const remove = registerShortcutCatalog("library_fixture", "books", loader)!
  onTestFinished(remove)
  function All() {
    return (
      <div>
        {useShortcutCatalog()
          .map((row) => row.label)
          .join(",")}
      </div>
    )
  }
  const view = (enabled: boolean) => (
    <Session plugins={enabled ? ["library_fixture"] : []}>
      <All />
    </Session>
  )
  const { rerender } = render(view(false))
  expect(loader).not.toHaveBeenCalled()
  rerender(view(true))
  expect(await screen.findByText("Open book")).toBeVisible()
  rerender(view(false))
  expect(screen.queryByText("Open book")).toBeNull()
  rerender(view(true))
  await screen.findByText("Open book")
  act(remove)
  expect(screen.queryByText("Open book")).toBeNull()
})

it("keeps keyboard hints independent of dispatch and mounts the supplied preferences view", () => {
  const run = vi.fn()
  const item = fixtureShortcut({ run })
  const view = (singleCharacter: boolean, hints: boolean) => (
    <ShortcutsProvider preferences={{ singleCharacter, hints }} preferencesView={() => <div>Settings</div>}>
      <Bind items={[item]} />
      <ShortcutKeycap incidental item={item} />
      <ShortcutPreferencesSlot onBack={() => {}} />
    </ShortcutsProvider>
  )
  const { rerender } = render(view(true, true))
  expect(screen.getByText("O")).toBeVisible()
  expect(screen.getByText("Settings")).toBeVisible()
  rerender(view(true, false))
  expect(screen.queryByText("O")).toBeNull()
  fireEvent.keyDown(window, { key: "o" })
  rerender(view(false, true))
  fireEvent.keyDown(window, { key: "o" })
  expect(run).toHaveBeenCalledOnce()
})

it("cycles visible regions and chooses the nearest copy and menu owner without leaking a page fallback", () => {
  const open = vi.fn()
  function Page() {
    const first = useRef<HTMLDivElement>(null)
    const second = useRef<HTMLDivElement>(null)
    useShortcutRegion(first)
    useShortcutRegion(second)
    useCopyTarget({ target: book, reference: "Page" })
    useCopyTarget({ target: book, reference: "Chapter" }, first)
    useContextualMenu({ target: book, open }, second)
    const cycle = useRegionCycle()
    const { copy, menu } = useShortcutFocus()
    useShortcutBindings([
      fixtureShortcut({ defaultCombo: "f6", run: () => cycle?.(1) }),
      fixtureShortcut({ id: "menu", defaultCombo: ".", run: () => menu?.open() })
    ])
    return (
      <>
        <div ref={first} tabIndex={0}>
          First
        </div>
        <div ref={second} tabIndex={0}>
          Second
        </div>
        <div>{copy?.reference}</div>
      </>
    )
  }
  render(
    <ShortcutsProvider>
      <Page />
    </ShortcutsProvider>
  )
  expect(screen.getByText("Page")).toBeVisible()
  fireEvent.keyDown(window, { key: "F6" })
  expect(screen.getByText("Chapter")).toBeVisible()
  fireEvent.keyDown(window, { key: "F6" })
  expect(screen.getByText("Second")).toHaveFocus()
  expect(screen.queryByText("Page")).toBeNull()
  fireEvent.keyDown(window, { key: "." })
  expect(open).toHaveBeenCalledOnce()
})

it("withdraws privileged catalog labels and mounted plugin shortcuts when access changes", async () => {
  const run = vi.fn()
  const item = fixtureShortcut({ plugin: "library_access", eligible: (context) => !!context.admin, run })
  const remove = registerShortcutCatalog("library_access", "access", async () => ({
    default: (context) => (context.admin ? [item] : [])
  }))!
  onTestFinished(remove)
  function Reader() {
    useShortcutBinding(item)
    const catalog = useShortcutCatalog()
    return (
      <>
        <Snapshots />
        <div>{catalog.map((row) => "Catalog " + row.label).join(",")}</div>
      </>
    )
  }
  const view = (admin: boolean, enabled: boolean) => (
    <Session admin={admin} plugins={enabled ? ["library_access"] : []}>
      <Reader />
    </Session>
  )
  const { rerender } = render(view(true, true))
  await screen.findByText("Catalog Open book")
  fireEvent.keyDown(window, { key: "o" })
  rerender(view(false, true))
  expect(screen.queryByText("Catalog Open book")).toBeNull()
  expect(screen.queryByText("Open book")).toBeNull()
  fireEvent.keyDown(window, { key: "o" })
  rerender(view(true, false))
  expect(screen.queryByText("Open book")).toBeNull()
  fireEvent.keyDown(window, { key: "o" })
  expect(run).toHaveBeenCalledOnce()
})

it("runs only the top dialog and restores the outer claim after teardown", () => {
  const calls: string[] = []
  function Dialog({ name }: { name: string }) {
    useShortcut(fixtureShortcut({ id: name, scope: "dialog", run: () => calls.push(name) }))
    return null
  }
  const view = (nested: boolean) => (
    <ShortcutsProvider>
      <ShortcutLayer>
        <Dialog name="outer" />
        {nested && (
          <ShortcutLayer>
            <Dialog name="inner" />
          </ShortcutLayer>
        )}
      </ShortcutLayer>
    </ShortcutsProvider>
  )
  const { rerender } = render(view(true))
  fireEvent.keyDown(window, { key: "o" })
  rerender(view(false))
  fireEvent.keyDown(window, { key: "o" })
  expect(calls).toEqual(["inner", "outer"])
})

it("does not treat dead Option keys as letters or leak an opted-out accelerator", () => {
  const run = vi.fn()
  const item = fixtureShortcut({ defaultCombo: "alt+a", run })
  const view = (disabledIds: string[]) => (
    <ShortcutsProvider preferences={{ disabledIds }}>
      <Bind items={[item]} />
      <Snapshots />
    </ShortcutsProvider>
  )
  const { rerender } = render(view([]))
  for (const key of ["Dead", "Process"]) fireEvent.keyDown(window, { key, altKey: true, code: "KeyA" })
  rerender(view([item.id]))
  expect(screen.queryByText(item.label)).toBeNull()
  expect(fireEvent.keyDown(window, { key: "a", code: "KeyA", altKey: true })).toBe(true)
  expect(run).not.toHaveBeenCalled()
})

it("keeps claimed keys from bubbling to legacy navigation without cancelling native defaults", () => {
  const legacy = vi.fn()
  const run = vi.fn()
  function Reader({ binding }: { binding: Partial<ShortcutBinding> }) {
    const root = useRef<HTMLDivElement>(null)
    useShortcutBinding(fixtureShortcut({ scope: "widget", root, defaultCombo: "n", run, ...binding }))
    return (
      <div ref={root} tabIndex={0}>
        Reader
      </div>
    )
  }
  const view = (binding: Partial<ShortcutBinding>) => (
    <Session>
      <Reader binding={binding} />
    </Session>
  )
  const { rerender } = render(view({ available: false }))
  const reader = screen.getByText("Reader")
  act(() => reader.focus())
  window.addEventListener("keydown", legacy)
  onTestFinished(() => window.removeEventListener("keydown", legacy))
  expect(fireEvent.keyDown(reader, { key: "n" })).toBe(true)
  rerender(view({ target: book }))
  expect(fireEvent.keyDown(reader, { key: "n" })).toBe(true)
  rerender(view({}))
  expect(fireEvent.keyDown(reader, { key: "n", repeat: true })).toBe(true)
  expect(legacy).not.toHaveBeenCalled()
  expect(run).not.toHaveBeenCalled()
  fireEvent.keyDown(reader, { key: "p" })
  expect(legacy).toHaveBeenCalledWith(expect.objectContaining({ key: "p" }))
})

it.each(["left", "right"])("isolates normalized conflicts across catalogs when %s loads first", async (first) => {
  const releases = new Map<string, () => void>()
  for (const name of ["left", "right"]) {
    const ready = new Promise<void>((resolve) => releases.set(name, resolve))
    const remove = registerShortcutCatalog("library_" + name, "books", async () => {
      await ready
      return {
        default: () => [
          fixtureShortcut({ id: name, label: name, defaultCombo: name === "left" ? "alt+shift+x" : "Shift+Alt+X" }),
          fixtureShortcut({ id: name + ".safe", label: name + " safe", defaultCombo: name[0] })
        ]
      }
    })!
    onTestFinished(remove)
  }
  function All() {
    return (
      <>
        {useShortcutCatalog().map((item) => (
          <div key={item.id}>{item.label}</div>
        ))}
      </>
    )
  }
  render(
    <Session plugins={["library_left", "library_right"]}>
      <All />
    </Session>
  )
  releases.get(first)!()
  await screen.findByText(first)
  releases.get(first === "left" ? "right" : "left")!()
  await screen.findByText("left safe")
  await screen.findByText("right safe")
  expect(screen.queryByText("left")).toBeNull()
  expect(screen.queryByText("right")).toBeNull()
})
