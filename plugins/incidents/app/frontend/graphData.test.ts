import { expect, it } from "vitest"
import { graphCSV, preview, readTable, type Series, type Point } from "./graphImport"
import { strokePoints } from "./graphData"

it("round trips independent samples, explicit gaps and quoted formula-like headers without changing numeric values", () => {
  const unit = '=test,"s"'
  const series: Series[] = ["=SUM(1,2)", '+a"b', "@x", "-x", "'literal", "x".repeat(100)].map((name, i) => ({
    name,
    unit,
    points: [
      [i, -2.51],
      [123, null],
      [456, 1.2e-16]
    ]
  }))
  const csv = graphCSV(series)
  expect(csv).toContain(`"'=SUM(1,2)","'+a""b","'@x","'-x"`)
  const table = readTable(csv)
  if ("error" in table) throw new Error(table.error)
  expect(table.columns[1].unit).toBe(unit)
  expect(preview(table, unit)).toEqual(series)
})

it("retains spikes, troughs and gap boundaries when simplifying dense strokes", () => {
  const points: Point[] = Array.from({ length: 2000 }, (_, i) => [i, i === 11 ? 99 : i === 12 ? -8 : i === 15 ? null : 2])
  const reduced = strokePoints(points, (t) => t / 2)
  expect(reduced.length).toBeLessThan(points.length)
  expect(reduced).toEqual(
    expect.arrayContaining([
      [11, 99],
      [12, -8],
      [14, 2],
      [15, null],
      [16, 2]
    ])
  )
  expect(reduced.every((p, i) => points[p[0]] === p && (!i || p[0] > reduced[i - 1][0]))).toBe(true)
})
