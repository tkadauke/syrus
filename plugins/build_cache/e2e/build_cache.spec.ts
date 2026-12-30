import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

test("signed-in admin views the Build Cache admin page and a Job's cache hit-rate card", async ({ page }) => {
  // The first plugin request loads its backend and frontend contributions in
  // the preview process. Leave headroom for that cold path on a busy CI host.
  test.slow()
  test.setTimeout(150_000)

  await signInAsDemo(page)

  const [dataResponse] = await Promise.all([
    page.waitForResponse((response) => new URL(response.url()).pathname === "/api/v1/app/admin/build_cache", { timeout: 120_000 }),
    page.goto("/admin/build_cache")
  ])
  expect(dataResponse.ok()).toBe(true)

  const main = page.getByRole("main", { name: "Admin build cache" })
  await expect(main.getByRole("heading", { name: "Build Cache", level: 1 })).toBeVisible()
  await expect(main.getByText("Inspect and clear the shared sccache compiler-cache bucket.")).toBeVisible()
  const notConfiguredNotice = main.getByText(/shared sccache bucket is not configured/i)
  const statsCard = main.getByRole("heading", { name: "Bucket footprint" })
  const loadedState = notConfiguredNotice.or(statsCard).first()
  await expect(loadedState).toBeVisible()

  if (await notConfiguredNotice.isVisible()) {
    await expect(statsCard).not.toBeVisible()
  } else {
    await expect(statsCard).toBeVisible()
    await expect(notConfiguredNotice).not.toBeVisible()
  }

  // The per-Job hit/miss card doesn't depend on the bucket being configured
  // -- it renders from a Workflow artifact recorded after a prepare/grader
  // command runs with sccache on PATH, seeded on the demo repository's
  // "Inspect preview dashboard states" job.
  await page.goto("/repositories")
  await page.getByRole("link", { name: "demo/syrus-preview" }).click()

  await expect(page.getByRole("heading", { name: "Recent jobs" })).toBeVisible()
  await page.getByRole("row").getByRole("link", { name: "Inspect preview dashboard states" }).click()

  await expect(page.getByRole("heading", { level: 1 })).toContainText("Inspect preview dashboard states")

  const sccacheCard = page.getByTestId("sccache-card")
  await expect(sccacheCard).toBeVisible()
  await expect(sccacheCard.getByRole("heading", { name: "Compiler Cache (sccache)" })).toBeVisible()

  await expect(sccacheCard.getByText("42", { exact: true })).toBeVisible()
  await expect(sccacheCard.getByText("8", { exact: true })).toBeVisible()
  await expect(sccacheCard.getByText("84.0%")).toBeVisible()
})
