import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { GeminiSetupSheet, looksLikeGeminiKey } from "./GeminiSetupSheet"
import { jsonResponse } from "../testSupport"

const labels = {
  title: "Set up Gemini",
  intro: "Walkthrough videos are analyzed with Gemini.",
  getKey: "Get a free API key",
  keyPlaceholder: "Paste your Gemini API key",
  validateAndSave: "Validate and save",
  validating: "Validating...",
  stageFormat: "Key format",
  stageReach: "Google reachability",
  stageVideo: "Video-capable model",
  saved: "Key saved.",
  keyHelp: "That does not look like a Gemini API key."
}

const VALID_KEY = "AIzaSy0123456789abcdefghijklmn" // 30 chars, no spaces

function renderSheet(props: { onClose?: () => void; onConfigured?: () => void } = {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <GeminiSetupSheet labels={labels} onClose={props.onClose ?? (() => {})} onConfigured={props.onConfigured ?? (() => {})} />
    </QueryClientProvider>
  )
}

function submitKey(key: string) {
  fireEvent.change(screen.getByPlaceholderText(labels.keyPlaceholder), { target: { value: key } })
  fireEvent.click(screen.getByRole("button", { name: labels.validateAndSave }))
}

describe("looksLikeGeminiKey", () => {
  it("rejects short strings", () => {
    expect(looksLikeGeminiKey("AIza123")).toBe(false)
    expect(looksLikeGeminiKey("")).toBe(false)
  })

  it("rejects strings containing spaces", () => {
    expect(looksLikeGeminiKey("AIza followed by words and words")).toBe(false)
  })

  it("rejects email addresses", () => {
    expect(looksLikeGeminiKey("walkthrough.videos@example-corp.com")).toBe(false)
  })

  it("accepts a 30-character machine token", () => {
    expect(VALID_KEY).toHaveLength(30)
    expect(looksLikeGeminiKey(VALID_KEY)).toBe(true)
  })

  it("tolerates surrounding whitespace on an otherwise valid key", () => {
    expect(looksLikeGeminiKey(`  ${VALID_KEY}  `)).toBe(true)
  })
})

describe("GeminiSetupSheet", () => {
  let validations: unknown[]
  let saves: unknown[]
  let valid: boolean
  beforeEach(() => {
    validations = []
    saves = []
    valid = true
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/credentials/test_gemini_key" && init?.method === "POST") {
        validations.push(JSON.parse(String(init.body)))
        return jsonResponse({
          credential_test: {
            credential: "gemini_api_key",
            ok: valid,
            message: valid ? "Gemini key works." : "Google rejected this key.",
            details: valid ? { model: "gemini-2.5-flash" } : {}
          }
        })
      }
      if (url === "/api/v1/app/credentials" && init?.method === "PATCH") saves.push(JSON.parse(String(init.body)).user)
      return jsonResponse({})
    })
  })
  afterEach(() => vi.restoreAllMocks())

  it("validates a good key end-to-end: stages cascade to ok, saves, and fires onConfigured", async () => {
    const onConfigured = vi.fn()
    renderSheet({ onConfigured })

    expect(screen.getByTestId("gemini-stage-format")).toHaveAttribute("data-status", "pending")
    submitKey(VALID_KEY)

    await waitFor(() => expect(screen.getByTestId("gemini-stage-video")).toHaveAttribute("data-status", "running"))
    expect(screen.getByTestId("gemini-stage-format")).toHaveAttribute("data-status", "ok")
    expect(screen.getByTestId("gemini-stage-reach")).toHaveAttribute("data-status", "ok")

    expect(await screen.findByRole("status")).toHaveTextContent(labels.saved)
    expect(screen.getByTestId("gemini-stage-video")).toHaveAttribute("data-status", "ok")
    expect(validations).toContainEqual({ gemini_api_key: VALID_KEY })
    expect(saves).toContainEqual({ gemini_api_key: VALID_KEY })

    await waitFor(() => expect(onConfigured).toHaveBeenCalledTimes(1))
  })

  it("marks the reach stage failed and skips the save when Google rejects the key", async () => {
    valid = false
    const onConfigured = vi.fn()
    renderSheet({ onConfigured })

    submitKey(VALID_KEY)

    await screen.findByRole("alert")
    expect(screen.getByTestId("gemini-stage-reach")).toHaveAttribute("data-status", "failed")
    expect(screen.getByRole("alert")).toHaveTextContent("Google rejected this key.")
    expect(screen.getByTestId("gemini-stage-video")).toHaveAttribute("data-status", "pending")
    expect(saves).toEqual([])
    expect(onConfigured).not.toHaveBeenCalled()
  })

  it("fails the format stage locally without calling the API for an obvious paste accident", async () => {
    const onConfigured = vi.fn()
    renderSheet({ onConfigured })

    submitKey("not a key")

    await screen.findByRole("alert")
    expect(screen.getByTestId("gemini-stage-format")).toHaveAttribute("data-status", "failed")
    expect(screen.getByRole("alert")).toHaveTextContent(labels.keyHelp)
    expect(validations).toEqual([])
    expect(saves).toEqual([])
    expect(onConfigured).not.toHaveBeenCalled()
  })

  it("validates immediately on paste, mirroring the Claude connector (no button click)", async () => {
    const onConfigured = vi.fn()
    renderSheet({ onConfigured })

    // Paste directly, without clicking Validate & save.
    const input = screen.getByPlaceholderText(labels.keyPlaceholder)
    fireEvent.paste(input, { clipboardData: { getData: () => VALID_KEY } })

    await screen.findByRole("status")

    expect(validations).toContainEqual({ gemini_api_key: VALID_KEY })
    await waitFor(() => expect(onConfigured).toHaveBeenCalledTimes(1))
  })
})
