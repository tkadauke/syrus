import { expect, test } from "@playwright/test"
import { signInAsDemo } from "./support/auth"
import { openJobsListFilteredByTitle } from "./support/dashboard"

test("active dashboard commands remain visible when moving up through a long selection menu", async ({ page }) => {
  test.slow()
  await signInAsDemo(page)
  await openJobsListFilteredByTitle(page, "preview")
  const actions = page.getByRole("button", { name: "Actions", exact: true })
  await actions.click()
  const menu = page.getByRole("dialog", { name: "Actions" })
  await menu.getByRole("button", { name: /Select all visible rows/ }).click()
  await expect(menu).toBeHidden()
  for (const [width, height] of [
    [1280, 800],
    [390, 844]
  ]) {
    await page.setViewportSize({ width, height })
    await actions.click()
    await expect(menu.getByRole("button", { name: /Copy identifiers/ })).toBeVisible()
    const input = menu.getByRole("textbox")
    await expect(input).toBeFocused()
    const first = await input.getAttribute("aria-activedescendant")
    expect(first).toBeTruthy()
    const count = await menu.getByRole("button").count()
    for (let i = 0; i < count; i++) {
      await input.press("ArrowUp")
      const active = await input.evaluate((field) => {
        const command = document.getElementById(field.getAttribute("aria-activedescendant")!)!
        const rect = command.getBoundingClientRect()
        return {
          id: command.id,
          belowSearch: rect.top >= field.getBoundingClientRect().bottom,
          unobscured: command.contains(document.elementFromPoint(rect.left + rect.width / 2, rect.bottom - 1))
        }
      })
      expect(active).toMatchObject({ belowSearch: true, unobscured: true })
      if (active.id === first) break
    }
    await expect(input).toHaveAttribute("aria-activedescendant", first!)
    await input.press("Escape")
    await expect(menu).toBeHidden()
  }
})
