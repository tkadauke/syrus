import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

test("signed-in user can view Claude's credential status and select it as the agent provider", async ({ page }) => {
  await signInAsDemo(page)

  // Agent-provider subscriptions are managed in the Credentials subscription
  // list; Claude is offered as a provider in its "Add subscription" dialog.
  await page.goto("/credentials")
  await expect(page.getByRole("heading", { name: "Credentials" })).toBeVisible()

  await expect(page.getByRole("heading", { name: "Provider subscriptions" })).toBeVisible()
  await page.getByRole("button", { name: "Add subscription" }).click()
  await expect(page.getByRole("dialog").getByLabel("Provider").getByRole("option", { name: /Claude/ })).toBeAttached()

  // Provider selection: the Agent Settings page lets the operator pick Claude
  // as their default agent provider.
  await page.goto("/settings/agent")
  await expect(page.getByRole("heading", { name: "Agent Settings" })).toBeVisible()

  const providerSelect = page.getByLabel("Agent provider")
  await expect(providerSelect.getByRole("option", { name: /Claude/ })).toBeAttached()
  const originalProvider = await providerSelect.inputValue()

  // By value: the option reads "Claude Code", and selectOption matches a
  // label exactly, so asking for "Claude" waits for an option that is never
  // going to appear.
  try {
    await providerSelect.selectOption("claude")
    await page.getByRole("button", { name: "Save", exact: true }).click()
    await expect(page.getByText("Agent settings updated.")).toBeVisible()
    await page.reload()
    await expect(providerSelect).toHaveValue("claude")
  } finally {
    await providerSelect.selectOption(originalProvider)
    await page.getByRole("button", { name: "Save", exact: true }).click()
    await expect(page.getByText("Agent settings updated.")).toBeVisible()
  }
})
