import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

test("signed-in user can view Claude's credential status and select it as the agent provider", async ({ page }) => {
  await signInAsDemo(page)

  // Agent-provider subscriptions are managed in the Credentials subscription
  // list; Claude is offered as a provider in its "Add subscription" dialog.
  await page.goto("/credentials")
  await expect(page.getByRole("heading", { name: "Credentials" })).toBeVisible()

  const panel = page.getByTestId("provider-accounts-panel")
  await expect(panel).toBeVisible()
  await panel.getByRole("button", { name: "Add subscription" }).click()
  await expect(page.getByRole("dialog").getByLabel("Provider").locator("option", { hasText: "Claude" })).toHaveCount(1)

  // Provider selection: the Agent Settings page lets the operator pick Claude
  // as their default agent provider.
  await page.goto("/settings/agent")
  await expect(page.getByRole("heading", { name: "Agent Settings" })).toBeVisible()

  const providerSelect = page.getByLabel("Agent provider")
  await expect(providerSelect.locator("option", { hasText: "Claude" })).toHaveCount(1)
  const originalProvider = await providerSelect.inputValue()

  // By value: the option reads "Claude Code", and selectOption matches a
  // label exactly, so asking for "Claude" waits for an option that is never
  // going to appear.
  await providerSelect.selectOption("claude")
  await page.getByRole("button", { name: "Save", exact: true }).click()

  await expect(page.getByText("Agent settings updated.")).toBeVisible()
  await expect(providerSelect).toHaveValue("claude")

  // Restore the demo user's original provider so other specs relying on the
  // seeded default aren't affected by this run.
  await providerSelect.selectOption(originalProvider)
  await page.getByRole("button", { name: "Save", exact: true }).click()
  await expect(page.getByText("Agent settings updated.")).toBeVisible()
})
