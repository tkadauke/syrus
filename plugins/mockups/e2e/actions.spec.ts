import { execFileSync } from "node:child_process"
import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

test("a linked version allows comparison, switching and leaving the preview on desktop and phone", async ({ page }) => {
  test.skip(Boolean(process.env.E2E_BASE_URL), "Uses a local chat with two preview versions.")
  const [chat, panel, first, last] = JSON.parse(
    execFileSync("bin/rails", [
      "runner",
      `
    user = User.find_by!(email_address: "demo@syrus.local")
    chat = ChatSession.create!(user:, title: "Preview versions")
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Garden", entry_file: "index.md", files: { "index.md" => "# Path" })
    first = panel.current_version.id
    PreviewPanel::Service.new(panel).update!(entry_file: "index.md", files: { "index.md" => "# Flower beds" })
    PreviewPanel::Service.open!(chat_session: chat, title: "Kitchen", entry_file: "index.md", files: { "index.md" => "# Table" })
    puts [chat.id, panel.id, first, panel.current_version.id].to_json
  `
    ])
      .toString()
      .trim()
      .split("\n")
      .at(-1)!
  )
  await signInAsDemo(page)
  for (const width of [1400, 390]) {
    await page.setViewportSize({ width, height: 844 })
    await page.goto(`/chats/${chat}?workspace=preview%3A${panel}&version=${first}`)
    const download = page.getByRole("link", { name: "Export Garden as zip" })
    await expect(download).toHaveAttribute("href", new RegExp("v=" + first + "$"))
    const actions = page.getByRole("button", { name: "Actions", exact: true })
    const dialog = page.getByRole("dialog", { name: "Actions" })
    async function chooseVersion(command: string) {
      await actions.click()
      await dialog.getByRole("button", { name: new RegExp(command) }).click()
      await dialog.getByRole("button", { name: new RegExp("^v" + last + " ") }).waitFor()
      await page.keyboard.press("Enter")
    }
    await chooseVersion("Compare versions")
    await expect(page.getByText(`v${first} ↔ v${last}`)).toBeVisible()
    await expect(dialog).toBeHidden()
    await expect(page.getByRole("heading", { name: "Path", exact: true })).toBeVisible()
    await expect(page.getByRole("heading", { name: "Flower beds", exact: true })).toBeVisible()
    await chooseVersion("Switch version")
    await expect(dialog).toBeHidden()
    await expect(download).toHaveAttribute("href", new RegExp("v=" + last + "$"))
    await page.getByRole("button", { name: "Kitchen", exact: true }).click()
    await expect(page.getByRole("link", { name: "Export Kitchen as zip" })).toBeVisible()
    await page.getByRole("button", { name: "Garden", exact: true }).click()
    await expect(download).toHaveAttribute("href", new RegExp("v=" + last + "$"))
  }
})
