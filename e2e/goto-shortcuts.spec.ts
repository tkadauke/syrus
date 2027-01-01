import { expect, test } from "@playwright/test"
import { skipWebKitWhenItCannotLaunch } from "./support/webkit"
import { signInAsDemo, waitForSpaBoot } from "./support/auth"

skipWebKitWhenItCannotLaunch()
test.use({ serviceWorkers: "block" })

test("numbered favorites work from the field, dialog controls and an ordinary page", async ({ page }) => {
  test.setTimeout(90_000)
  await signInAsDemo(page)
  // Keep the shared demo account untouched and isolate keyboard behavior from
  // provider discovery deadlines. The fixture owns two destinations with gaps.
  const provider = {
    id: "library.pages",
    plugin: "library",
    categories: ["navigation"],
    order: 0,
    owns: ["page:library"],
    routes: ["/repositories", "/dashboard/jobs"],
    minQueryLength: 20
  }
  await page.route(
    "**/dashboard/jobs",
    async (route) => {
      const response = await route.fetch()
      const body = (await response.text()).replace(/(<script id="syrus-bootstrap-data"[^>]*>)([\s\S]*?)<\/script>/, (_, start, json) => {
        const data = JSON.parse(json)
        data.go_to = { scope: "library", tabs: [], providers: [provider] }
        return start + JSON.stringify(data).replaceAll("<", "\\u003c") + "</script>"
      })
      await route.fulfill({ response, body })
    },
    { times: 1 }
  )
  // Rails would reject the fixture scope on the first foreground visit and invalidate the shortcuts.
  await page.route("**/api/v1/app/navigation/visit", async (route) => {
    const { scope } = route.request().postDataJSON()
    await route.fulfill({ json: { scope, targets: [] } })
  })
  await page.route("**/api/v1/app/navigation/favorites", async (route) => {
    const { scope } = route.request().postDataJSON()
    await route.fulfill({
      json: {
        scope,
        revision: "ordered",
        failed: false,
        shortcutsEnabled: true,
        targets: [
          { position: 2, id: "page:library:repositories", owner: provider.id, title: "Repositories", category: "navigation", url: "/repositories" },
          { position: 9, id: "page:library:jobs", owner: provider.id, title: "Jobs", category: "navigation", url: "/dashboard/jobs" }
        ]
      }
    })
  })
  await page.goto("/dashboard/jobs")
  await waitForSpaBoot(page)
  await page.keyboard.press("g")
  const dialog = page.getByRole("dialog", { name: "Go to" })
  const input = dialog.getByRole("combobox")
  const favorite = dialog.locator('[aria-keyshortcuts="Control+Shift+2"]')
  await expect(favorite).toBeVisible()
  await expect(favorite.locator("..").getByText("Shift", { exact: true })).toBeVisible()
  const caps = favorite.locator("..").locator("kbd")
  await expect(caps).toHaveText(["Ctrl", "Shift", "2"])
  const row = await caps.evaluateAll((keys) => keys.map((key) => key.getBoundingClientRect().top))
  expect(new Set(row).size).toBe(1)
  await input.press("2")
  await expect(input).toHaveValue("2")
  await input.press("Control+Shift+Digit2")
  await expect(page).toHaveURL(/\/repositories$/)
  await expect(dialog).toBeHidden()
  await page.keyboard.press("Control+Shift+Digit9")
  await expect(page).toHaveURL(/\/dashboard\/jobs$/)
  await page.keyboard.press("g")
  await expect(favorite).toBeVisible()
  await page.setViewportSize({ width: 390, height: 720 })
  await expect(favorite.locator("..").getByText("Shift", { exact: true })).toBeHidden()
  expect(await dialog.evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(true)
  await dialog.getByRole("button", { name: "All", exact: true }).press("Control+Shift+Digit2")
  await expect(page).toHaveURL(/\/repositories$/)
})
