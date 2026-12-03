import { describe, expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import cognitionWriteMemoryToolCard, { examples } from "./cognition_write_memory"

function context(overrides: Partial<ToolCardContext> = {}): ToolCardContext {
  return { toolName: "cognition_write_memory", resultBody: "", resultError: false, parsedResult: null, ...overrides }
}

describe("cognition_write_memory tool card", () => {
  it("registers under the exact provider-owned tool name", () => {
    expect(cognitionWriteMemoryToolCard.toolName).toBe("cognition_write_memory")
  })

  it("uses the bounded server outcome without inventing persistence", () => {
    expect(
      cognitionWriteMemoryToolCard.collapsedSummary?.(
        context({
          parsedResult: { content: [{ type: "text", text: "Cognition created a draft; the memory has not been approved or saved." }] }
        })
      )
    ).toContain("not been approved or saved")
  })

  it("provides catalog fixtures for every reviewable write outcome", () => {
    expect(examples.map((example) => example.id)).toEqual(["saved", "drafted", "pending_confirmation", "rejected"])
    expect(examples[0].resultError).toBeUndefined()
    expect(examples[3]).toEqual(expect.objectContaining({ id: "rejected", resultError: true }))
    for (const example of examples) {
      expect(example.input?.content).toEqual(expect.any(String))
      expect(example.parsedResult).toMatchObject({ content: [expect.objectContaining({ text: expect.any(String) })] })
    }
  })
})
