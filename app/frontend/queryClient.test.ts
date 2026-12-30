import { afterEach, describe, expect, it, vi } from "vitest"

import type { BrowserErrorPayload } from "./api/browserErrors"
import { jsonResponse } from "./testSupport"
import { reportHandledError } from "./lib/handledErrorReporting"
import { createQueryClient } from "./queryClient"
import { announceAppUpdate, resetAppUpdateForTests } from "./lib/appUpdate"

function captureReports() {
  const reports: BrowserErrorPayload[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (url === "/api/v1/app/browser_errors") reports.push(JSON.parse(String(init?.body)).browser_error)
    return jsonResponse({ id: 1, fingerprint: "fp", occurrence_count: 1 })
  })
  return reports
}

afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  resetAppUpdateForTests()
})

describe("createQueryClient", () => {
  it("uses network-friendly defaults for queries", () => {
    const options = createQueryClient().getDefaultOptions().queries
    expect(options).toMatchObject({
      staleTime: 30_000,
      refetchOnWindowFocus: false
    })
    expect(options?.retry).toBeTypeOf("function")
    expect((options?.retry as (count: number, error: Error) => boolean)(0, new Error("failed"))).toBe(true)

    announceAppUpdate("breaking", "api:1->2")
    expect((options?.retry as (count: number, error: Error) => boolean)(0, new Error("failed"))).toBe(false)
  })

  it("reports terminal query and mutation failures with central fallback context", async () => {
    const reports = captureReports()
    vi.useFakeTimers()
    const client = createQueryClient()

    const queryError = new Error("query failed")
    const mutationError = new Error("mutation failed")
    await expect(client.fetchQuery({ queryKey: ["private", "query", "values"], queryFn: () => Promise.reject(queryError), retry: false })).rejects.toBe(
      queryError
    )
    const mutation = client.getMutationCache().build(client, { mutationFn: () => Promise.reject(mutationError) })
    await expect(mutation.execute(undefined)).rejects.toBe(mutationError)
    await vi.runAllTimersAsync()

    expect(reports).toHaveLength(2)
    expect(reports.map((payload) => payload.metadata.handled_error)).toEqual(
      expect.arrayContaining([
        { surface: "react_query", operation: "query", stage: "terminal", recoverability: "unknown" },
        { surface: "react_query", operation: "mutation", stage: "terminal", recoverability: "unknown" }
      ])
    )
    expect(JSON.stringify(reports)).not.toContain("private")
  })

  it("does not duplicate a terminal failure explicitly reported by its surface", async () => {
    const reports = captureReports()
    vi.useFakeTimers()
    const client = createQueryClient()
    const error = new Error("save failed")

    const mutation = client.getMutationCache().build(client, { mutationFn: () => Promise.reject(error) })
    await expect(mutation.execute(undefined)).rejects.toBe(error)
    reportHandledError(error, { surface: "job_editor", operation: "save", stage: "request", recoverability: "retryable" })
    await vi.runAllTimersAsync()

    expect(reports).toHaveLength(1)
    expect(reports[0].metadata.handled_error).toMatchObject({ surface: "job_editor", stage: "request" })
  })
})
