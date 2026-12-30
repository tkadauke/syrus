import { describe, expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import cognitumWriteMemoryToolCard, { examples } from "./cognitum_write_memory"

function context(overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return { toolName: "cognitum_write_memory", resultBody: "", resultError: false, parsedResult: null, ...overrides }
}

describe("cognitum_write_memory tool card", () => {
  it("registers under the exact provider-owned tool name", () => {
    expect(cognitumWriteMemoryToolCard.toolName).toBe("cognitum_write_memory")
  })

  it("uses the bounded server outcome without inventing persistence", () => {
    expect(
      cognitumWriteMemoryToolCard.collapsedSummary?.(
        context({
          parsedResult: { content: [{ type: "text", text: "Cognitum created a draft; the memory has not been approved or saved." }] }
        })
      )
    ).toContain("not been approved or saved")
  })

  it("provides catalog fixtures for every reviewable write outcome", () => {
    expect(examples.map((example) => example.id)).toEqual(expect.arrayContaining(["saved", "drafted", "pending_confirmation", "rejected"]))
    expect(examples.find(({ id }) => id === "saved")?.resultError).toBeUndefined()
    expect(examples.find(({ id }) => id === "rejected")).toEqual(expect.objectContaining({ id: "rejected", resultError: true }))
    for (const example of examples) {
      expect(example.input?.content).toEqual(expect.any(String))
      expect(example.parsedResult).toMatchObject({ content: [expect.objectContaining({ text: expect.any(String) })] })
    }
  })
})
