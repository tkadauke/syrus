import { describe, expect, it } from "vitest"
import { editorState } from "../monitorsFixtures"
import { build, definitionKey, draftFrom, emptyStep, freshAssertionId, freshStepId } from "./editorDraft"

function loaded() {
  const state = editorState()
  return draftFrom({ name: state.monitor.name, targetId: state.monitor.target_id, settings: state.monitor, definition: state.definition })
}

describe("editorDraft", () => {
  it("builds the definition it was loaded from", () => {
    const state = editorState()

    const built = build(loaded())

    expect(built.errors).toEqual([])
    expect(built.definition.steps).toEqual(state.definition?.steps)
    expect(built.settings).toEqual({
      interval_minutes: 5,
      after_deploy: true,
      alert_policy: "investigate",
      notification_channels: ["ops"],
      product_regression_handling: "offer_fix"
    })
  })

  it("reports a part that is not valid JSON at its step and sends nothing for it", () => {
    const draft = loaded()
    draft.steps[0].configText = "{ not json"
    draft.steps[0].assertions[1].text = "[]"
    draft.steps[0].extractsText = "{}"
    draft.variablesText = "[1]"

    const { errors } = build(draft)

    expect(errors).toHaveLength(4)
    expect(errors).toEqual(
      expect.arrayContaining([
        { phase: "steps", stepId: "health", part: "config" },
        { phase: "steps", stepId: "health", part: "assertion", index: 1 },
        { phase: "steps", stepId: "health", part: "extracts" },
        { phase: "definition", part: "variables" }
      ])
    )
  })

  it("keeps a script step's source apart from its config and puts it back when building", () => {
    const draft = loaded()
    draft.steps = [{ ...emptyStep("check", "script"), configText: '{"timeout_ms": 5000}', source: "export default async () => {}" }]

    expect(build(draft).definition.steps[0]).toMatchObject({
      id: "check",
      type: "script",
      config: { timeout_ms: 5000, source: "export default async () => {}" }
    })
    const again = draftFrom({ name: "x", targetId: 1, settings: editorState().monitor, definition: build(draft).definition })
    expect(again.steps[0].source).toBe("export default async () => {}")
    expect(again.steps[0].configText).not.toContain("source")
  })

  it("carries a disabled step's reason and expiry, and omits them for an enabled step", () => {
    const draft = loaded()
    draft.steps[0] = { ...draft.steps[0], enabled: false, disabledReason: "flaky", disabledUntil: "2030-01-01T00:00:00Z" }

    expect(build(draft).definition.steps[0]).toMatchObject({ enabled: false, disabled_reason: "flaky", disabled_until: "2030-01-01T00:00:00Z" })
    expect(build(loaded()).definition.steps[0]).not.toHaveProperty("enabled")
  })

  it("rejects a non-integer interval locally", () => {
    const draft = loaded()
    draft.settings.interval_minutes = "five"

    expect(build(draft).errors).toContainEqual({ phase: "definition", part: "settings" })
  })

  it("keys a dry run to the exact definition and target, and numbers new ids past the taken ones", () => {
    const draft = loaded()
    const before = definitionKey(draft.targetId, build(draft).definition)
    draft.steps[0].assertions[0].text = JSON.stringify({ id: "status_ok", type: "status", op: "equals", value: 201 })

    expect(definitionKey(draft.targetId, build(draft).definition)).not.toBe(before)
    expect(definitionKey("2", build(loaded()).definition)).not.toBe(before)
    expect(freshStepId({ ...draft, steps: [emptyStep("step_1"), emptyStep("step_2")] })).toBe("step_3")
    expect(freshAssertionId(draft.steps[0])).toBe("check_3")
  })
})
