import { render, screen, waitFor } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { CodeBlock } from "./CodeBlock"
import * as highlighterLib from "../lib/highlighter"
import { jsonResponse } from "../testSupport"

describe("CodeBlock", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders Shiki tokens as spans colored with --shiki-token-* custom properties", async () => {
    render(<CodeBlock code={"class User\nend\n"} lang="ruby" />)

    const keyword = await screen.findByText("class")
    expect(keyword.tagName).toBe("SPAN")
    expect(keyword.style.color).toBe("var(--shiki-token-keyword)")
    expect(screen.getByText("User").style.color).toBe("var(--shiki-token-function)")
    expect(screen.getByRole("code").textContent).toBe("class User\nend\n")
  })

  it("renders plain, unhighlighted text when there is no recognized language", () => {
    render(<CodeBlock code="class User" lang={null} />)

    const code = screen.getByRole("code")
    expect(code?.textContent).toBe("class User")
    expect(code?.querySelector("span")).toBeNull()
  })

  it("applies the given className to the wrapping <pre>", () => {
    const { container } = render(<CodeBlock className="my-code" code="x" lang={null} />)

    expect(container.querySelector("pre")).toHaveClass("my-code")
  })

  it("degrades to plain text without an unhandled rejection when the highlighter fails to load (e.g. CSP-blocked WASM)", async () => {
    const failure = new Error("wasm-unsafe-eval blocked")
    vi.spyOn(highlighterLib, "tokenizeLines").mockRejectedValue(failure)
    const reports: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/browser_errors") reports.push(JSON.parse(String(init?.body)).browser_error)
      return jsonResponse({})
    })
    const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {})

    render(<CodeBlock code="class User" lang="ruby" />)

    await waitFor(() => expect(warnSpy.mock.calls.some((args) => args.includes(failure))).toBe(true))
    expect(reports).toContainEqual(
      expect.objectContaining({
        metadata: expect.objectContaining({
          handled_error: expect.objectContaining({
            surface: "code_block",
            operation: "highlight",
            stage: "tokenize",
            recoverability: "non_retryable"
          })
        })
      })
    )

    const code = screen.getByRole("code")
    expect(code?.textContent).toBe("class User")
    expect(code?.querySelector("span")).toBeNull()
  })
})
