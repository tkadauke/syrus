import { expect, test } from "@playwright/test"
import { readFileSync } from "node:fs"
import { signInAsDemo } from "./support/auth"

test.use({ hasTouch: true })

test("work status pills use legible theme colors and respect reduced motion", async ({ page }) => {
  await signInAsDemo(page)
  await page.goto("/design_system")
  const gallery = page.getByRole("heading", { name: "Job and Epic status" }).locator("..")
  await expect(gallery.locator("[data-work-motion=dock]")).toHaveCount(1)
  await expect(gallery.locator("[data-work-motion=fade]")).toHaveCSS("width", "4px")
  await page.emulateMedia({ reducedMotion: "no-preference" })
  await expect(gallery.locator("[data-work-motion=dock]")).toHaveCSS("animation-name", "work-dock")
  await page.emulateMedia({ reducedMotion: "reduce" })
  await expect.poll(() => gallery.evaluate(el => el.getAnimations({ subtree: true }).length)).toBe(0)

  const summary = gallery.locator("summary")
  const counts = summary.getByText("Running · 1 of 4")
  await summary.focus()
  await expect(counts).toBeVisible()
  await summary.blur()
  await summary.hover()
  await expect(counts).toBeVisible()
  await summary.tap()
  await expect(gallery.locator("details")).toHaveAttribute("open", "")

  const css = readFileSync("app/assets/tailwind/generated/themes.generated.css", "utf8")
  const themes = [...new Set(Array.from(css.matchAll(/data-theme="([^"]+)"/g), match => match[1]))]
  expect(themes).toContain("sand")
  const results = await gallery.evaluate((el, themes) => {
    // Canvas normalizes computed color(srgb ...) and rgb(...) alike.
    const ctx = document.createElement("canvas").getContext("2d")!
    function luminance(color: string) {
      ctx.clearRect(0, 0, 1, 1)
      ctx.fillStyle = color
      ctx.fillRect(0, 0, 1, 1)
      const pixel = ctx.getImageData(0, 0, 1, 1).data
      if (pixel[3] !== 255) throw new Error(`Expected an opaque pill color, got ${color}`)
      const [r, g, b] = Array.from(pixel, value => {
        const c = value / 255
        return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4
      })
      return .2126 * r + .7152 * g + .0722 * b
    }
    const root = document.documentElement
    const pills = Array.from(el.querySelectorAll<HTMLElement>("[data-work-tone]"))
    const ratios: Record<string, number> = {}
    for (const theme of ["", ...themes, "custom"]) {
      root.dataset.theme = theme
      for (const dark of [false, true]) {
        root.classList.toggle("dark", dark)
        if (theme === "custom") root.style.setProperty("--color-info", dark ? "#d1faff" : "#103344")
        for (const pill of pills) {
          const { color, backgroundColor } = getComputedStyle(pill)
          if (theme === "custom" && pill.dataset.workTone === "info" && color !== (dark ? "rgb(209, 250, 255)" : "rgb(16, 51, 68)")) {
            throw new Error(`Custom info token did not reach the pill (${color})`)
          }
          const fg = luminance(color)
          const bg = luminance(backgroundColor)
          const key = [theme, dark, pill.dataset.workTone].join("/")
          ratios[key] = Math.min(ratios[key] ?? Infinity, (Math.max(fg, bg) + .05) / (Math.min(fg, bg) + .05))
        }
      }
    }
    return ratios
  }, themes)
  for (const theme of ["", ...themes, "custom"]) {
    for (const dark of [false, true]) {
      for (const tone of ["neutral", "info", "warning", "danger", "success"]) {
        const key = [theme, dark, tone].join("/")
        expect(results[key], `Missing contrast measurement for ${key}`).toBeDefined()
      }
    }
  }
  for (const [key, ratio] of Object.entries(results)) expect(ratio, key).toBeGreaterThanOrEqual(4.5)
})
