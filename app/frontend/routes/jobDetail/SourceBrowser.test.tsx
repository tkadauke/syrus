import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../../testSupport"
import { DEFAULT_REVIEW_DIFF_SETTINGS } from "../../api/reviewDiffSettings"
import { ReviewDiffSettingsModal } from "./ReviewDiffSettingsModal"

const metricGutterOptions = [{ id: "coverage.pr", label: "PR coverage" }]

function renderModal(options: { metricGutterOptions?: typeof metricGutterOptions } = {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <ReviewDiffSettingsModal initialSettings={DEFAULT_REVIEW_DIFF_SETTINGS} metricGutterOptions={options.metricGutterOptions} onClose={() => {}} />
    </QueryClientProvider>
  )
  return client
}

afterEach(() => {
  vi.restoreAllMocks()
})

describe("ReviewDiffSettingsModal", () => {
  it("persists each changed setting immediately and updates the shared query cache", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          line_wrapping: "wrap"
        },
        message: "Review settings updated."
      })
    )
    const client = renderModal()

    fireEvent.change(screen.getByLabelText("Line wrapping"), { target: { value: "wrap" } })

    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/review_diff_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ review_diff_settings: { line_wrapping: "wrap" } })
        })
      )
    )
    await waitFor(() =>
      expect(client.getQueryData(["review_diff_settings"])).toMatchObject({
        review_diff_settings: { line_wrapping: "wrap" }
      })
    )
  })

  it("persists boolean settings without a save button", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          syntax_highlighting: false
        }
      })
    )
    renderModal()

    fireEvent.click(screen.getByLabelText("Syntax highlighting"))

    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/review_diff_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ review_diff_settings: { syntax_highlighting: false } })
        })
      )
    )
    expect(screen.queryByRole("button", { name: "Save" })).not.toBeInTheDocument()
  })

  it("keeps numeric drafts local until the user commits a valid value", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          context_lines: 150
        }
      })
    )
    renderModal()

    const contextLines = screen.getByLabelText("Context lines")
    fireEvent.change(contextLines, { target: { value: "1" } })

    expect(contextLines).toHaveValue(1)
    expect(fetchSpy).not.toHaveBeenCalled()

    fireEvent.change(contextLines, { target: { value: "150" } })
    expect(fetchSpy).not.toHaveBeenCalled()

    fireEvent.blur(contextLines)

    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/review_diff_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ review_diff_settings: { context_lines: 150 } })
        })
      )
    )
  })

  it("does not replace a focused numeric draft when another setting save responds", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          line_wrapping: "wrap",
          context_lines: DEFAULT_REVIEW_DIFF_SETTINGS.context_lines
        }
      })
    )
    const client = renderModal()

    const contextLines = screen.getByLabelText("Context lines")
    fireEvent.focus(contextLines)
    fireEvent.change(contextLines, { target: { value: "1" } })
    fireEvent.change(screen.getByLabelText("Line wrapping"), { target: { value: "wrap" } })

    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/review_diff_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ review_diff_settings: { line_wrapping: "wrap" } })
        })
      )
    )
    await waitFor(() =>
      expect(client.getQueryData(["review_diff_settings"])).toMatchObject({
        review_diff_settings: { line_wrapping: "wrap" }
      })
    )
    expect(contextLines).toHaveValue(1)
  })

  it("persists the metric gutter setting when metric options are available", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        review_diff_settings: {
          ...DEFAULT_REVIEW_DIFF_SETTINGS,
          metric_gutter: "off"
        }
      })
    )
    renderModal({ metricGutterOptions })

    const selector = screen.getByLabelText("Metric gutter")
    expect(selector).toHaveValue("coverage.pr")
    expect(within(selector).getByRole("option", { name: "Off" })).toBeInTheDocument()
    expect(within(selector).getByRole("option", { name: "PR coverage" })).toBeInTheDocument()

    fireEvent.change(selector, { target: { value: "off" } })

    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/review_diff_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ review_diff_settings: { metric_gutter: "off" } })
        })
      )
    )
  })
})
