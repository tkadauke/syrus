import { act, fireEvent, render, screen } from "@testing-library/react"
import { useRef } from "react"
import { expect, it, vi } from "vitest"
import { ShortcutsProvider, useParentShortcuts } from "../contexts/ShortcutsContext"
import { ShortcutSelectionStatus, useShortcutCollection, useVisibleTabs } from "./navigation"
import { fixtureShortcut } from "./testing"

function describeItem(id: string) {
  const { surface, icon, aliases, group, scope } = fixtureShortcut()
  return { surface, icon, aliases, group, scope, id, label: id }
}

it("derives tab hints, help and dispatch from one ready array, including overflow and reorder", () => {
  const select = vi.fn()
  const tabs = Array.from({ length: 13 }, (_, index) => ({
    id: "Tab " + index,
    hidden: index === 0,
    disabled: index === 2,
    accessible: index !== 3
  }))
  function Tabs({ ready, reverse }: { ready: boolean; reverse: boolean }) {
    const visible = useVisibleTabs({
      tabs: reverse ? [...tabs].reverse() : tabs,
      current: "Tab 1",
      ready,
      select,
      describe: (tab) => describeItem(tab.id),
      previous: describeItem("Back"),
      next: describeItem("Forward")
    })
    const help = useParentShortcuts()
    return (
      <>
        {visible.map(({ tab, key }) => (
          <div key={tab.id}>
            {tab.id} ({key})
          </div>
        ))}
        {help.map((item) => (
          <div key={item.id}>
            {item.defaultCombo} = {item.label}
          </div>
        ))}
      </>
    )
  }
  const view = (ready: boolean, reverse = false) => (
    <ShortcutsProvider>
      <Tabs ready={ready} reverse={reverse} />
    </ShortcutsProvider>
  )
  const { rerender } = render(view(true))
  expect(screen.getByText("Tab 11 (9)")).toBeVisible()
  expect(screen.getByText("Tab 12 ()")).toBeVisible()
  expect(screen.getByText("2 = Tab 4")).toBeVisible()
  for (const key of ["0", "1", "9", "[", "]"]) fireEvent.keyDown(window, { key })
  expect(select.mock.calls.map(([tab]) => tab.id)).toEqual(["Tab 1", "Tab 11", "Tab 12", "Tab 4"])
  rerender(view(true, true))
  expect(screen.getByText("1 = Tab 12")).toBeVisible()
  fireEvent.keyDown(window, { key: "]" })
  expect(select).toHaveBeenLastCalledWith(tabs[12])
  rerender(view(false))
  select.mockClear()
  for (const key of ["1", "[", "]"]) fireEvent.keyDown(window, { key })
  expect(select).not.toHaveBeenCalled()
  expect(screen.queryByText("1 = Tab 12")).toBeNull()
})

it("moves only a focused list, extends from its anchor and restores identity across refresh and back", () => {
  const memory = { current: null as string | null }
  const extend = vi.fn()
  const preview = vi.fn()
  function List({ ids }: { ids: string[] }) {
    const root = useRef<HTMLDivElement>(null)
    const list = useShortcutCollection({
      root,
      ids,
      memory,
      movement: { next: describeItem("next"), previous: describeItem("previous"), first: describeItem("first"), last: describeItem("last") },
      operations: {
        toggle: { ...describeItem("toggle"), run: () => {} },
        extend: { ...describeItem("extend"), run: extend },
        preview: { ...describeItem("preview"), run: preview }
      }
    })
    return (
      <div ref={root}>
        {ids.map((id) => (
          <div key={id} {...list.rowProps(id)}>
            {id}
            <button type="button">Details</button>
          </div>
        ))}
        {list.showHints && <div>Hints</div>}
        <ShortcutSelectionStatus message={list.active} />
      </div>
    )
  }
  const view = (ids: string[]) => (
    <ShortcutsProvider>
      <input aria-label="Filter" />
      <List ids={ids} />
    </ShortcutsProvider>
  )
  const { rerender, unmount } = render(view(["A", "B", "C"]))
  fireEvent.keyDown(window, { key: "End" })
  expect(document.body).toHaveFocus()
  const row = (label: string) => screen.getByText(label, { selector: "div" })
  act(() => row("A").focus())
  fireEvent.keyDown(row("A"), { key: "j", repeat: true })
  expect(row("B")).toHaveFocus()
  expect(screen.getByText("Hints")).toBeVisible()
  fireEvent.keyDown(row("B"), { key: "x" })
  fireEvent.keyDown(row("B"), { key: "End" })
  fireEvent.keyDown(row("C"), { key: "X", shiftKey: true })
  expect(extend).toHaveBeenCalledWith("C", "B")
  expect(screen.getByRole("status")).toHaveTextContent("C")
  fireEvent.keyDown(row("C"), { key: " ", repeat: true })
  fireEvent.keyDown(screen.getAllByRole("button")[2], { key: " " })
  expect(preview).not.toHaveBeenCalled()
  fireEvent.keyDown(row("C"), { key: " " })
  expect(preview).toHaveBeenCalledWith("C", "B")
  fireEvent.pointerDown(row("C"))
  expect(screen.queryByText("Hints")).toBeNull()
  rerender(view(["C", "A", "B"]))
  expect(row("C")).toHaveFocus()
  rerender(view(["A", "B"]))
  rerender(view(["A", "B", "C"]))
  expect(row("C")).toHaveFocus()
  rerender(view(["A", "B"]))
  const filter = screen.getByLabelText("Filter")
  act(() => filter.focus())
  rerender(view(["A", "B", "C"]))
  expect(filter).toHaveFocus()
  act(() => row("C").focus())
  unmount()
  render(view(["A", "C"]))
  expect(row("C")).toHaveFocus()
  fireEvent.keyDown(row("C"), { key: "Home" })
  expect(row("A")).toHaveFocus()
})
