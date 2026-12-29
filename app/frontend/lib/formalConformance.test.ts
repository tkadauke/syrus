import { QueryClient } from "@tanstack/react-query"
import { afterEach, describe, expect, it, vi } from "vitest"
import entityMergeFixture from "../../../formal/fixtures/entity_merge.json"
import eventSequenceFixture from "../../../formal/fixtures/event_sequence.json"
import { resetAppEventSequenceTracking, trackAppEventSequence } from "./appEvents"
import { readEntity, resetEntityStoreForTest, upsertEntity } from "./entityStore"

type EntityMergeCase = {
  input: { jobStatus?: boolean; writes: Array<{ rev: number; a: number | null; b: number | null }> }
  output: { rev: number | null; a: number | null; b: number | null }
}

type EventSequenceCase = {
  input: { deliveries: number[] }
  output: { applied: number[] }
}

afterEach(() => {
  vi.useRealTimers()
  resetEntityStoreForTest()
})

describe("frontend formal conformance", () => {
  it("matches EntityMerge for every committed write sequence", () => {
    expect(entityMergeFixture.model).toBe("entity_merge")

    for (const fixtureCase of entityMergeFixture.cases as EntityMergeCase[]) {
      resetEntityStoreForTest()

      const [a, b] = fixtureCase.input.jobStatus ? ["closure_reason", "work_status"] : ["a", "b"]
      for (const write of fixtureCase.input.writes) {
        const fields: Record<string, number> = {}
        if (write.a != null) fields[a] = write.a
        if (write.b != null) fields[b] = write.b
        upsertEntity({ kind: "jobs", id: 1, fields, revision: write.rev, source: "formal_conformance" })
      }

      const entity = readEntity("jobs", 1)
      if (fixtureCase.input.jobStatus) expect(entity?.knownFields.has(b)).toBe(fixtureCase.output.b != null)
      expect(
        { rev: entity?.revision ?? null, a: entity?.fields[a] ?? null, b: entity?.fields[b] ?? null },
        JSON.stringify(fixtureCase.input)
      ).toEqual(fixtureCase.output)
    }
  })

  it("matches EventSequence for every committed delivery trace", () => {
    vi.useFakeTimers()
    expect(eventSequenceFixture.model).toBe("event_sequence")

    for (const fixtureCase of eventSequenceFixture.cases as EventSequenceCase[]) {
      const queryClient = new QueryClient()
      const applied: number[] = []

      for (const sequence of fixtureCase.input.deliveries) {
        const outcome = trackAppEventSequence(queryClient, { type: "formal.conformance", sequence })
        if (outcome !== "duplicate") applied.push(sequence)
      }

      expect(applied, JSON.stringify(fixtureCase.input)).toEqual(fixtureCase.output.applied)
      resetAppEventSequenceTracking(queryClient)
      queryClient.clear()
    }
  })
})
