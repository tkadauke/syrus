import { render, screen, waitFor } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { WhiteboardScenePreview } from "./whiteboardSnapshotPreview"

vi.mock("@excalidraw/excalidraw", () => ({
  convertToExcalidrawElements: vi.fn((elements) => elements),
  exportToSvg: vi.fn().mockRejectedValue(new Error("canvas export failed"))
}))

describe("WhiteboardScenePreview handled errors", () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it("keeps the preview fallback and reports serialization failures", async () => {
    const reports: unknown[] = []
    vi.stubGlobal("fetch", async (path: string, options?: RequestInit) => {
      if (path === "/api/v1/app/browser_errors" && options?.method === "POST") {
        reports.push(JSON.parse(String(options.body)).browser_error)
      }
      return Response.json({})
    })
    render(<WhiteboardScenePreview item={{ title: "Scene", alt: "Scene preview", src: null }} scene={{ elements: [], appState: {}, files: {} }} />)

    expect(await screen.findByText("Scene preview unavailable")).toBeVisible()
    expect(screen.queryByRole("img", { name: "Scene preview" })).not.toBeInTheDocument()
    await waitFor(() =>
      expect(reports).toContainEqual(
        expect.objectContaining({
          name: "Error",
          recoverable: true,
          metadata: expect.objectContaining({
            handled_error: expect.objectContaining({
              surface: "whiteboard_scene",
              operation: "render_preview",
              stage: "serialize",
              recoverability: "retryable"
            })
          })
        })
      )
    )
  })
})
