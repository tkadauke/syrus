import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

test("signed-in user can view a repository memory entry from the list and its detail", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/memories")
  await expect(page.getByRole("heading", { name: "Memories", level: 1 })).toBeVisible()

  const content = `E2E fixture memory: prefer terse status updates in chat. (${Date.now()})`
  await page.getByRole("button", { name: "Create memory", exact: true }).click()

  const createDialog = page.getByRole("dialog", { name: "Create memory" })
  await createDialog.getByLabel("Scope", { exact: true }).selectOption({ label: "Repository" })
  await createDialog.getByLabel("Repository", { exact: true }).selectOption({ label: "demo/syrus-preview" })
  await createDialog.getByLabel("Content").fill(content)
  await createDialog.getByRole("button", { name: "Save", exact: true }).click()

  const row = page.getByRole("row").filter({ hasText: content })
  await expect(row).toContainText("demo/syrus-preview")
  await row.getByRole("button", { name: "See more" }).click()

  const detailDialog = page.getByRole("dialog", { name: "Memory content" })
  await expect(detailDialog).toBeVisible()
  await expect(detailDialog).toContainText(content)
})
