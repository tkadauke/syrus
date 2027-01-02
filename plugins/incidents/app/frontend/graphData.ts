import { parseStamp, type Point, type Series } from "./graphImport"

export type WindowRange = { start: number; end: number }
export type Marker = { kind: "event" | "deployment"; at: string; end?: string; label: string }
export type Milestone = { kind: "started_at" | "impact_ended_at" | "detected_at" | "mitigated_at"; at: string; end?: string; pending?: boolean }

export function validMarker(marker: Marker) {
  const start = parseStamp(marker.at)
  return !!marker.label.trim() && start !== undefined && (!marker.end || (parseStamp(marker.end) ?? -Infinity) > start)
}

export function extent(series: Series[]): WindowRange {
  let start = Infinity,
    end = -Infinity
  for (const { points } of series) {
    start = Math.min(start, points[0][0])
    end = Math.max(end, points[points.length - 1][0])
  }
  return { start, end }
}

export function peakRange(series: Series[], hidden: number[], minutes: number, full: WindowRange) {
  if (!minutes) return full
  const visible = series.flatMap((line, i) => (hidden.includes(i) ? [] : line.points))
  const peak = visible.reduce((best, point) => ((point[1] ?? -Infinity) >= (best[1] ?? -Infinity) ? point : best))
  const length = Math.min(full.end - full.start, minutes * 60000)
  const start = Math.max(full.start, Math.min(full.end - length, peak[0] - length / 2))
  return { start, end: start + length }
}

// Reduce only continuous strokes. Retain extrema in time order, plus both
// ends of every bucket so that steps and explicit gaps stay in place.
export function strokePoints(points: Point[], x: (stamp: number) => number) {
  if (points.length <= 600) return points
  const result: Point[] = []
  for (let i = 0; i < points.length;) {
    const first = i,
      bucket = Math.floor(x(points[i][0]) / 3)
    let low = i,
      high = i
    if (points[i++][1] !== null) {
      while (i < points.length && points[i][1] !== null && Math.floor(x(points[i][0]) / 3) === bucket) {
        if (points[i][1]! < points[low][1]!) low = i
        if (points[i][1]! > points[high][1]!) high = i
        i++
      }
    }
    for (const index of new Set([first, Math.min(low, high), Math.max(low, high), i - 1])) result.push(points[index])
  }
  return result
}

export function nearest(times: number[], target: number) {
  let left = 0,
    right = times.length - 1
  while (left < right) {
    const mid = Math.floor((left + right) / 2)
    if (times[mid] < target) left = mid + 1
    else right = mid
  }
  return left && target - times[left - 1] < times[left] - target ? left - 1 : left
}
