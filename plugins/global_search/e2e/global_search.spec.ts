import { test, expect } from "@playwright/test"
import { execFileSync } from "node:child_process"
import { signInAsDemo } from "../../../e2e/support/auth"

test("signed-in user finds the seeded demo Epic from the sidebar search box", async ({ page }) => {
  await signInAsDemo(page)

  // Exercise the same exact-reference syntax as the sidebar shortcut.
  const searchBox = page.getByLabel("Search Syrus")
  await searchBox.fill(demoEpicSlug())
  await searchBox.press("Enter")

  await page.waitForURL((url) => url.pathname === "/search")
  await expect(page.getByRole("heading", { name: "Search", level: 1 })).toBeVisible()

  const epicResult = page.getByRole("article").filter({ has: page.getByRole("link", { name: "Preview the operator workflow" }) })
  await expect(epicResult).toBeVisible()
  await expect(epicResult.getByText("demo/syrus-preview")).toBeVisible()
})

// The demo Epic's slug is its id, which depends on what else the database
// has seen -- it is the first slug only on a database where it happened to be
// the first Epic. Ask for it rather than assuming.
function demoEpicSlug(): string {
  const output = execFileSync(
    "bin/rails",
    [
      "runner",
      `
    puts Epic.find_by!(title: "Preview the operator workflow").slug
  `
    ],
    { encoding: "utf8", env: process.env, stdio: ["ignore", "pipe", "inherit"] }
  )

  return output.trim().split(/\r?\n/).at(-1) || "EPIC-1"
}

test("Go to merges indexed and direct hits and opens the best message in a Chat", async ({ page }) => {
  test.setTimeout(90_000)
  await signInAsDemo(page)
  await page.goto("/repositories")
  const sidebar = page.getByLabel("Search Syrus")
  await sidebar.focus()
  await sidebar.press("g")
  await expect(sidebar).toHaveValue("g")
  const dialog = page.getByRole("dialog", { name: "Go to" })
  await expect(dialog).toBeHidden()
  await sidebar.fill("")
  await page.getByTestId("goto-trigger").click()
  const input = dialog.getByRole("combobox")
  const list = dialog.getByRole("listbox")
  // Require both inputs to the merge. A single row from just one surviving
  // source would otherwise make a broken lookup look like deduplication.
  const title = "Preview the operator workflow"
  const sources = new Map<string, Set<string>>()
  page.on("response", async (response) => {
    if (!response.url().endsWith("/api/v1/app/navigation/search") || !response.ok()) return
    const { provider, query } = response.request().postDataJSON()
    if (!query) return
    const data = await response.json()
    const batches: Record<string, { targets: { title: string }[] }> = data.batches ?? { [provider]: data }
    for (const [source, batch] of Object.entries(batches)) {
      if (!batch.targets.some((row) => row.title === title)) continue
      if (!sources.has(query)) sources.set(query, new Set())
      sources.get(query)!.add(source)
    }
  })
  const epic = list.getByRole("option", { name: /Preview the operator workflow/ })
  await input.fill(title)
  await expect(epic).toBeVisible()
  const slug = (await epic.innerText()).match(/EPIC-\d+/)![0]
  for (const query of [title, slug]) {
    await input.fill(query)
    await expect(list).toHaveAttribute("aria-busy", "false")
    const direct = query === title ? "core.epics" : "core.slugs"
    await expect.poll(() => [...(sources.get(query) ?? [])]).toEqual(expect.arrayContaining([direct, "global_search.index"]))
    await expect(epic).toHaveCount(1)
    await expect(epic).toHaveAttribute("aria-selected", "true")
  }
  await input.fill("azurite")
  const chat = list.getByRole("option", { name: /Navigation anchor fixture/ })
  await expect(chat).toContainText("azurite azurite azurite")
  await expect(list).toHaveAttribute("aria-busy", "false")
  await expect(chat).toHaveCount(1)
  await chat.click()
  await expect(page).toHaveURL(/\/chats\/\d+\?message_id=\d+/)
  const message = new URL(page.url()).searchParams.get("message_id")
  await expect(page.locator(`#chat_message_${message}`)).toContainText("azurite azurite azurite")
  const composer = page.getByRole("textbox")
  await composer.press("g")
  await expect(composer).toHaveValue("g")
  await expect(dialog).toBeHidden()
  await composer.fill("")
})
