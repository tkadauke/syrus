import { expect, test } from "@playwright/test"
import { signInAsDemo } from "./support/auth"

// Keep the service worker from bypassing the page-local config fixture.
test.use({ serviceWorkers: "block" })

test("plugin config only submits on explicit Save", async ({ page }) => {
  await signInAsDemo(page)

  const plugin = {
    name: "config_fixture",
    display_name: "Config fixture",
    enabled: true,
    extension_points: [],
    config_schema: [{ key: "destination", label: "Destination", type: "string" }],
    config: { destination: "Original" }
  }
  const endpoint = `/api/v1/app/admin/plugins/${plugin.name}`
  const patches: unknown[] = []
  await page.route(endpoint, (route) => route.fulfill({ json: { plugin } }))
  await page.route(`${endpoint}/config`, async (route) => {
    const request = route.request()
    expect(request.method()).toBe("PATCH")
    const body = request.postDataJSON()
    patches.push(body)
    plugin.config = body.config
    await route.fulfill({ json: { config: plugin.config, config_schema: plugin.config_schema } })
  })

  await page.goto(`/admin/plugins/${plugin.name}`)
  const edit = page.getByRole("button", { name: "Edit", exact: true })
  const destination = page.getByRole("textbox", { name: "Destination" })
  await edit.click()
  expect(patches).toEqual([])
  await expect(destination).toHaveValue("Original")
  await destination.fill("Discarded")
  await expect(destination).toHaveValue("Discarded")
  await page.getByRole("button", { name: "Cancel", exact: true }).click()
  await expect(edit).toBeVisible()
  expect(patches).toEqual([])

  await edit.click()
  await expect(destination).toHaveValue("Original")
  await destination.fill("Updated")
  expect(patches).toEqual([])
  await page.getByRole("button", { name: "Save", exact: true }).click()
  await expect(edit).toBeVisible()
  await expect(destination).toHaveCount(0)
  await expect(page.getByText("Updated", { exact: true })).toBeVisible()
  expect(patches).toMatchObject([{ config: { destination: "Updated" } }])
})
