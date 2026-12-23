import { describe, expect, it } from "vitest"
import { ApiError } from "../../api/client"
import { staleRangeErrorMessage } from "./staleRangeError"

const t = (key: string, options?: Record<string, unknown>) => `${key}:${options?.ref ?? ""}`

describe("staleRangeErrorMessage", () => {
  it("uses the structured unknown_revision code and refs", () => {
    const error = new ApiError("No such ref.", {
      status: 404,
      code: "unknown_revision",
      payload: { error: { code: "unknown_revision", refs: ["abc123", "def456"] } }
    })

    expect(staleRangeErrorMessage(error, t)).toBe("source_diff_stale_ref_error:abc123, def456")
  })

  it("does not read 'unknown ref' wording from a message without the code", () => {
    const error = new ApiError("unknown ref abc123", { status: 500, code: "internal_error" })

    expect(staleRangeErrorMessage(error, t)).toBe("unknown ref abc123")
  })
})
