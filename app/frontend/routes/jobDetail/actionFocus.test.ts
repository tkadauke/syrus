import { expect, it } from "vitest"
import { runFocus } from "./actionFocus"

const run = { id: 4, entity_revision: 6, state: "failed", updated_at: null }
const attempt = { id: 2, steps: [{ id: 3, runs: [run] }] }
const failure = { actions: { retry_failed_step_action: { workflow_id: 2, step_id: 3 } }, workflows: [attempt] }

it("binds the indicated failed step and never falls back to historical or ambiguous runs", () => {
  expect(runFocus(failure)).toEqual({ type: "run", id: "4", revision: "6" })
  expect(runFocus({ ...failure, actions: {} })).toBeUndefined()
  expect(runFocus({ ...failure, workflows: [{ ...attempt, id: 42 }] })).toBeUndefined()
  expect(runFocus({ ...failure, workflows: [{ ...attempt, steps: [{ id: 3, runs: [run, { ...run, id: 5 }] }] }] })).toBeUndefined()
})

it("withdraws running focus when active work is truncated or ends", () => {
  const workflow = { ...attempt, steps: [{ id: 3, runs: [{ ...run, state: "running" }] }] }
  const active = { actions: {}, active_work: { workflow_id: 2 }, workflows: [workflow] }
  expect(runFocus(active)?.id).toBe("4")
  expect(runFocus({ ...active, workflows: [{ ...workflow, steps_truncated: true }] })).toBeUndefined()
  expect(runFocus({ ...active, active_work: null })).toBeUndefined()
})
