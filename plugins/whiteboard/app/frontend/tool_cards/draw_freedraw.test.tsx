import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import i18n from "i18next"
import drawFreedrawToolCard, { examples } from "./draw_freedraw"

function context(overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return { toolName: "draw_freedraw", resultBody: "", resultError: false, parsedResult: null, ...overrides }
}

describe("draw_freedraw tool card", () => {
  it("renders every stroke field, element metadata, and a scaled path preview", () => {
    render(
      <>
        {drawFreedrawToolCard.renderExpanded(
          context({
            input: {
              x: 12,
              y: 34,
              points: [[-10, 4], { x: 30, y: 24 }, [70, -6]],
              pressures: [0.2, 0.6, 0.9],
              simulate_pressure: false,
              stroke_width: 4,
              color: "#123456"
            },
            parsedResult: { id: "free-42", version: 7 }
          })
        )}
      </>
    )

    expect(screen.getByText("free-42")).toBeInTheDocument()
    expect(screen.getByText("v7")).toBeInTheDocument()
    expect(screen.getByText("3 points")).toBeInTheDocument()
    for (const value of ["12", "34", "0.2, 0.6, 0.9", "4", "#123456", "No"]) expect(screen.getByText(value)).toBeInTheDocument()
    expect(screen.getByLabelText("#123456")).toHaveStyle({ backgroundColor: "#123456" })
    const preview = screen.getByRole("img", { name: "Drew freehand path: Points" })
    expect(preview).toHaveAttribute("viewBox", "0 0 160 64")
    expect(preview.querySelector("path")?.getAttribute("d")).toMatch(/^M[\d.]+ [\d.]+ L[\d.]+ [\d.]+ L[\d.]+ [\d.]+$/)
  })

  it("preserves both bends of a long stroke in one path of at most 128 points", () => {
    const points = Array.from({ length: 10_000 }, (_, index) => {
      const progress = index / 9_999
      return [progress * 100, 20 * Math.sin(2 * Math.PI * progress)]
    })
    render(<>{drawFreedrawToolCard.renderExpanded(context({ input: { x: 0, y: 0, points }, parsedResult: { id: "large", version: 1 } }))}</>)

    expect(screen.getByText("10000 points")).toBeInTheDocument()
    const preview = screen.getByRole("img", { name: "Drew freehand path: Points" })
    const paths = preview.querySelectorAll("path")
    expect(paths).toHaveLength(1)
    const path = paths[0].getAttribute("d") ?? ""
    const samples = Array.from(path.matchAll(/[ML]([\d.]+) ([\d.]+)/g), ([, x, y]) => ({ x: Number(x), y: Number(y) }))
    expect(samples.length).toBeLessThanOrEqual(128)
    expect(preview).toHaveAttribute("data-preview-point-count", String(samples.length))
    // In the 160 × 64 viewBox the wave dips below the midline, then rises above it.
    expect(
      samples.some(({ x, y }) => x < 80 && y > 48),
      "The first bend should reach the bottom quarter"
    ).toBe(true)
    expect(
      samples.some(({ x, y }) => x > 80 && y < 16),
      "The second bend should reach the top quarter"
    ).toBe(true)
  })

  it("shows stroke details for wrapped results", () => {
    render(
      <>
        {drawFreedrawToolCard.renderExpanded(
          context({
            input: {
              x: 1,
              y: 2,
              points: [
                [0, 0],
                [2, 3]
              ],
              pressures: [0.5, 0.8],
              simulate_pressure: true,
              color: "red",
              stroke_width: 2
            },
            parsedResult: { result: { id: "wrapped-free", version: 9 } }
          })
        )}
      </>
    )

    expect(drawFreedrawToolCard.collapsedSummary?.(context({ parsedResult: { result: { id: "wrapped-free", version: 9 } } }))).toBe(
      "Drew freehand path · wrapped-free"
    )
    expect(screen.getByText("wrapped-free")).toBeInTheDocument()
    for (const detail of ["2 points", "0.5, 0.8", "Yes", "red", "v9"]) expect(screen.getByText(detail)).toBeVisible()
  })

  it("renders failure and empty result states", () => {
    const { unmount } = render(
      <>
        {drawFreedrawToolCard.renderExpanded(
          context({
            input: { x: 1, y: 2, points: [[0, 0]] },
            resultBody: "Canvas element limit exceeded",
            resultError: true,
            parsedResult: { error_class: "Whiteboard::Canvas::ElementLimitExceeded", message: "Canvas element limit exceeded" }
          })
        )}
      </>
    )
    expect(screen.getByText("Canvas element limit exceeded")).toBeInTheDocument()
    unmount()
    render(<>{drawFreedrawToolCard.renderExpanded(context())}</>)
    expect(screen.getByText("Waiting for a result")).toBeInTheDocument()
  })

  it("redacts sensitive values before displaying them", () => {
    render(
      <>
        {drawFreedrawToolCard.renderExpanded(
          context({ input: { x: 0, y: 0, points: [[0, 0]], pressures: ["token=super-secret-value"] }, parsedResult: { id: "secure", version: 1 } })
        )}
      </>
    )
    expect(screen.getByText("token=[redacted]")).toBeInTheDocument()
    expect(screen.queryByText(/super-secret-value/)).not.toBeInTheDocument()
  })

  it("provides provider-agnostic catalog examples", () => {
    const ids = examples.map(({ id }) => id)
    expect(ids).toEqual(expect.arrayContaining(["pressure_stroke", "pending", "element_limit"]))
    expect(ids, "Catalog example IDs must be unique").toEqual([...new Set(ids)])
    for (const example of examples) expect(example.sourceType, example.id).toBe("generic")
  })

  it("localizes the path preview's accessible name", async () => {
    await i18n.changeLanguage("de")
    try {
      render(
        <>
          {drawFreedrawToolCard.renderExpanded(
            context({
              input: {
                x: 0,
                y: 0,
                points: [
                  [0, 0],
                  [1, 1]
                ]
              },
              parsedResult: { id: "localized", version: 1 }
            })
          )}
        </>
      )
      expect(screen.getByRole("img", { name: "Freihandpfad gezeichnet: Punkte" })).toBeInTheDocument()
    } finally {
      await i18n.changeLanguage("en")
    }
  })
})
