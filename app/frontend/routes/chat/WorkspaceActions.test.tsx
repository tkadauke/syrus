import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished } from "vitest"
import { ActionScope } from "../../actions/ActionScope"
import { ShortcutsProvider } from "../../contexts/ShortcutsContext"
import { WorkspaceActions } from "./WorkspaceActions"

function workspace(singleCharacter: boolean) {
  return (
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: ["example"] } }}>
        <ShortcutsProvider preferences={{ singleCharacter }}>
          <span>Selected text</span>
          <WorkspaceActions provider="example.preview" target="Preview" />
        </ShortcutsProvider>
      </ActionScope>
    </MemoryRouter>
  )
}

it("respects the single-character preference while keeping the Actions button available", () => {
  render(workspace(false))
  fireEvent.keyDown(document, { key: ">" })
  expect(screen.queryByRole("dialog")).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  expect(screen.getByRole("dialog", { name: "Actions" })).toBeVisible()
})

it("leaves selected text alone until the selection is cleared", () => {
  render(workspace(true))
  const selection = window.getSelection()!
  onTestFinished(() => selection.removeAllRanges())
  selection.selectAllChildren(screen.getByText("Selected text"))
  fireEvent.keyDown(document, { key: ">" })
  expect(screen.queryByRole("dialog")).toBeNull()
  selection.removeAllRanges()
  fireEvent.keyDown(document, { key: ">", shiftKey: true })
  expect(screen.getByRole("dialog", { name: "Actions" })).toBeVisible()
})
