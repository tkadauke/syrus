import { execFileSync } from "node:child_process"
import { test, expect, type Locator } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

// Wide enough viewport to clear both AppChromeV2's lg (1024px) sidebar
// breakpoint and ChatWorkspace's own 1280px split-view breakpoint
// (CHAT_WORKSPACE_SPLIT_MIN_WIDTH), so the workspace tabs render inline
// instead of collapsing to the mobile tab bar.
test.use({ viewport: { width: 1400, height: 900 } })

test("signed-in user can draw a shape on a chat's whiteboard and see it persist across reload", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/dashboard")
  await page.getByRole("button", { name: "New Chat", exact: true }).click()
  await expect(page).toHaveURL(/\/chats\/(\d+)$/)
  const chatId = page.url().match(/\/chats\/(\d+)$/)?.[1]

  // The workspace side panel starts collapsed; open it, then switch to the
  // plugin-registered Whiteboard tab (available on every chat).
  await page.getByRole("button", { name: "Open workspace panel" }).click()
  await page.getByRole("button", { name: "Whiteboard", exact: true }).click()
  await expect(page.getByText("Empty canvas. Start sketching, or ask the agent to draw something.")).toBeVisible()

  const canvas = page.getByText("Drawing canvas", { exact: true })
  await expect(canvas).toBeVisible()
  // The toolbar icon overlays its radio input.
  await page.getByRole("radio", { name: "Rectangle" }).check({ force: true })
  await expect(page.getByRole("radio", { name: /Rectangle/i })).toBeChecked()
  const box = await canvas.boundingBox()
  if (!box) throw new Error("Whiteboard canvas did not render.")

  const whiteboardSaved = page.waitForResponse(
    (response) => response.request().method() === "PATCH" && response.url().includes(`/api/v1/app/chats/${chatId}/whiteboard`)
  )
  await page.mouse.move(box.x + 80, box.y + 80)
  await page.mouse.down()
  await page.mouse.move(box.x + 260, box.y + 240, { steps: 10 })
  await page.mouse.up()
  expect((await whiteboardSaved).ok()).toBe(true)

  await expect(page.getByText("1 canvas element")).toBeVisible()

  // Reload to prove the drawn shape (the Excalidraw scene) persisted
  // server-side, not just in client-side React state.
  await page.reload()
  // The active tab is remembered in localStorage, but the panel's open state
  // is not restored here: initialWorkspacePanelState forces it collapsed for a
  // chat with no messages, whatever the stored preference, so the composer
  // gets the room on a chat that has not started. This chat never sends one.
  // Reopening is incidental -- what is under test is that the scene came back
  // from the server.
  await page.getByRole("button", { name: "Open workspace panel" }).click()
  await expect(page.getByText("1 canvas element")).toBeVisible()
})

// Real viewport measurements cover the expanded cards. jsdom cannot measure wrapping.
test("expanded whiteboard tools fit phone and desktop chat widths", async ({ page }) => {
  test.skip(Boolean(process.env.E2E_BASE_URL), "Uses a local chat with recorded drawing results.")
  const chatPath = execFileSync("bin/rails", [
    "runner",
    `
    user = User.find_by!(email_address: "demo@syrus.local")
    chat = ChatSession.create!(user:, title: "Whiteboard card layout")
    id = "element-" + "a" * 80
    scene = { elements: [{ type: "rectangle", id: "box" }], files: {}, appState: {} }
    saved = Whiteboard::Snapshot.create_from_scene!(chat_session: chat, scene:, kind: "manual", name: "Plan")
    backup = Whiteboard::Snapshot.create_from_scene!(chat_session: chat, scene:, kind: "auto_before_load")
    calls = {
      draw_frame: [{ name: "Plan" * 25, width: 100, height: 80 }, { id: "frame-" + id }],
      draw_line: [{ points: [[0, 0], [5, 5], [10, 0]] }, { id: "line" }],
      draw_freedraw: [{ x: 1, y: 2, points: [[0, 0], [2, 3]], pressures: [0.3, 0.7] }, { id: "stroke-" + id }],
      draw_arrow: [{ from_id: "source-element-with-a-long-id", to_id: "target-element-with-a-long-id" }, { id: "connector" }],
      draw_embed: [{ link: "https://example.com/" + id }, { id: "embed" }],
      move_element: [{}, { from_id: "moved-" + id, to_id: "target-" + id, delta_x: 15, delta_y: 20 }],
      delete_element: [{ id: "deleted-" + id, type: "rectangle", label: "Decision" }, { id: "deleted-" + id, label_id: "decision-label" }],
      read_scene: [{}, scene],
      update_scene: [scene, { replaced: true }],
      save_canvas: [{}, { saved: true, snapshot_id: saved.id, name: "Plan" }],
      clear_canvas: [{}, { cleared: true, snapshot_id: saved.id }],
      load_canvas: [{ mode: "replace" }, { loaded: true, snapshot_id: saved.id, auto_saved_snapshot_id: backup.id, elements_added: 1 }],
      draw_image: [{ data_url: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=" }, { id: "image", file_id: "diagram" }]
    }
    examples = calls.to_a << [:draw_embed, [{ link: "javascript:" + id }, { id: "unsafe-embed" }]]
    examples.each_with_index do |(tool, (input, result)), index|
      name = tool.to_s
      call_id = "drawing-#{index}"
      chat.messages.create!(role: "tool_use", tool_name: name, tool_use_id: call_id,
        content: { type: "tool_use", id: call_id, name:, input: })
      chat.messages.create!(role: "tool_result", tool_name: name, tool_use_id: call_id,
        content: { type: "tool_result", tool_use_id: call_id, content: result.merge(version: 1, chat_session_id: chat.id).to_json, is_error: false })
    end
    puts "/chats/#{chat.id}"
  `
  ])
    .toString()
    .trim()

  await signInAsDemo(page)
  for (const width of [375, 1400]) {
    await page.setViewportSize({ width, height: 900 })
    await page.goto(chatPath)
    const stream = page.getByTestId("chat-message-stream")
    for (const title of [
      "Draw frame",
      "Draw line",
      "Draw freedraw",
      "Draw arrow",
      "Move element",
      "Delete element",
      "Read scene",
      "Update scene",
      "Save canvas",
      "Clear canvas",
      "Load canvas",
      "Draw image"
    ]) {
      await stream.getByText(title, { exact: true }).click()
    }
    for (const embed of await stream.getByText("Draw embed", { exact: true }).all()) await embed.click()
    await stream.getByText("3 points").click()
    for (const text of [
      /^PlanPlan/,
      /^frame-element-/,
      /^stroke-element-/,
      /^moved-element-/,
      /^target-element-/,
      /^deleted-element-/,
      /^javascript:element-/,
      /^https:\/\/example.com\/element-/
    ]) {
      const value = stream.getByText(text).first()
      await expect(value).toBeVisible()
      expect(
        await value.evaluate((node) => {
          const range = document.createRange()
          range.selectNodeContents(node)
          const bounds = range.getBoundingClientRect()
          return bounds.left >= 0 && bounds.right <= window.innerWidth && node.scrollWidth <= node.clientWidth + 1
        }),
        String(text)
      ).toBe(true)
    }
    // Each pair stacks on a phone and shares a row on desktop.
    await expectResponsivePair(stream.getByText("1. (0, 0)"), stream.getByText("2. (5, 5)"), width)
    for (const [title, left, right] of [
      ["Draw freedraw", "Details", "Points"],
      ["Move element", "To", "ΔX / ΔY"],
      ["Delete element", "Details", "Label ID"]
    ]) {
      const card = stream.getByRole("article").filter({ hasText: title })
      await expectResponsivePair(card.getByText(left, { exact: true }), card.getByText(right, { exact: true }), width)
    }
    const source = stream.getByRole("button", { name: "Copy source-element-with-a-long-id to clipboard" })
    const target = stream.getByRole("button", { name: "Copy target-element-with-a-long-id to clipboard" })
    await expectResponsivePair(source, target, width)

    for (const name of [
      "Open Scene preview",
      "Open Replacement scene",
      "Open Plan",
      "Open Auto-saved canvas snapshot",
      /^Open Snapshot #\d+$/,
      /^Open Pre-load backup #\d+$/
    ]) {
      const preview = stream.getByRole("button", { name, exact: true })
      await expect(preview).toBeVisible()
      const box = await preview.boundingBox()
      if (width < 640) {
        // The preview fills the available card width, allowing for the chat gutters.
        expect(box!.width).toBeGreaterThan(width * 0.7)
        expect(box!.x + box!.width).toBeLessThanOrEqual(width)
      } else {
        await expect(preview).toHaveCSS("width", "288px")
      }
    }

    await stream.getByRole("button", { name: "Open diagram" }).click()
    const dialog = page.getByRole("dialog", { name: "Whiteboard image" })
    await expect(dialog).toBeVisible()
    const modal = await dialog.boundingBox()
    expect(modal!.width).toBe(width < 640 ? width : 960)
    if (width < 640) expect(modal!.height).toBe(900)
    await page.keyboard.press("Escape")
    await expect(dialog).toBeHidden()
  }
})

async function expectResponsivePair(first: Locator, second: Locator, width: number) {
  await expect(first).toBeVisible()
  await expect(second).toBeVisible()
  const left = (await first.boundingBox())!
  const right = (await second.boundingBox())!
  expect(right.y < left.y + left.height, `${first} and ${second} should share a row only on desktop`).toBe(width >= 640)
}
