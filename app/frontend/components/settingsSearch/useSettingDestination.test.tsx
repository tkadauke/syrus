import { render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it } from "vitest"
import { useSettingDestination } from "./useSettingDestination"

const fields = [{ id: "notifications" }]

function CollapsedSettings() {
  useSettingDestination(fields)
  return (
    <details>
      <summary>Preferences</summary>
      <details>
        <summary>Messages</summary>
        <label>
          <input type="checkbox" id="notifications" /> Notifications
        </label>
      </details>
    </details>
  )
}

it("reveals nested sections without toggling the linked checkbox", async () => {
  render(
    <MemoryRouter initialEntries={["/settings#notifications"]}>
      <CollapsedSettings />
    </MemoryRouter>
  )
  const control = await screen.findByRole("checkbox", { name: "Notifications" })
  await waitFor(() => expect(control).toBeVisible())
  expect(control).not.toBeChecked()
  expect(control.parentElement).toHaveFocus()
})
