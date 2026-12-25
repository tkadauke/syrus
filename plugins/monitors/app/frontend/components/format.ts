import type { MonitorState, RunState } from "../api/monitors"

export type Tone = "red" | "green" | "blue" | "gray" | "amber"

export const MONITOR_STATE_TONES: Record<MonitorState, Tone> = { passing: "green", failing: "red", flaky: "amber", disabled: "gray", unknown: "gray" }

export const RUN_STATE_TONES: Record<RunState, Tone> = {
  queued: "gray",
  running: "blue",
  passed: "green",
  failed: "red",
  cancelled: "gray",
  interrupted: "amber"
}

export function formatDuration(totalSeconds: number | null | undefined) {
  if (totalSeconds == null) return "–"
  if (totalSeconds < 1) return `${Math.round(totalSeconds * 1000)} ms`
  if (totalSeconds < 60) return `${totalSeconds < 10 ? totalSeconds.toFixed(1) : Math.round(totalSeconds)} s`
  const minutes = Math.floor(totalSeconds / 60)
  return `${minutes} m ${Math.round(totalSeconds % 60)} s`
}

export function formatMilliseconds(value: number | null | undefined) {
  return value == null ? "–" : formatDuration(value / 1000)
}

export function formatPercent(rate: number | null) {
  return rate == null ? "–" : `${Math.round(rate * 100)}%`
}
