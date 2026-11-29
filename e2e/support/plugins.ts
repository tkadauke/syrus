import { expect, type Page } from "@playwright/test"

// After clicking a plugin's Enable button on /admin/plugins, wait until the
// enable has actually happened. Enabling navigates to the plugin's own page
// (/admin/plugins/<name>) once the request succeeds; the list is not reloaded.
//
// Waiting for "a Disable button" alone is not that: the list shows one for
// every other enabled plugin, so it passed while the enable request was still
// in flight. On a loaded host the spec's next page.goto then read the plugin
// registry from before the enable -- "Page unavailable" for the plugin's own
// page -- and the spec failed far from its cause.
export async function waitForPluginEnabled(page: Page, pluginName: string) {
  await expect(page).toHaveURL(new RegExp(`/admin/plugins/${pluginName}$`), { timeout: 60_000 })
  await expect(page.getByRole("button", { name: "Disable" }).first()).toBeVisible({ timeout: 60_000 })
}
