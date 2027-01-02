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

test("Enter opens dashboard and selection pickers without activating Back", async ({ page }) => {
  test.slow()
  await signInAsDemo(page)
  await openJobsListFilteredByTitle(page, "preview")
  const actions = page.getByRole("button", { name: "Actions", exact: true })
  const menu = page.getByRole("dialog", { name: "Actions" })
  await actions.click()
  await menu.getByRole("button", { name: /Select all visible rows/ }).click()
  await expect(menu).toBeHidden()

  for (const viewport of [
    { width: 1280, height: 800 },
    { width: 390, height: 844 }
  ]) {
    await page.setViewportSize(viewport)
    await actions.click()
    const search = menu.getByRole("textbox")
    for (const [command, option] of [
      ["Group by", "No grouping"],
      ["Change priority", "High"]
    ]) {
      await search.fill(command)
      await expect(menu.getByRole("button", { name: new RegExp(command) })).toBeEnabled()
      await search.press("Enter")
      const picker = page.getByRole("dialog", { name: command })
      await expect(picker.getByRole("button", { name: option, exact: true })).toBeVisible()
      await page.keyboard.press("Escape")
      await expect(search).toBeFocused()
    }
    await search.press("Escape")
    await expect(menu).toBeHidden()
  }
})
