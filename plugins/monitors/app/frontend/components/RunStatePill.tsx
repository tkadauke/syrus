import { useT } from "@app/hooks/useT"
import { TonePill, type PillTone } from "@app/components/StatusPill"
import type { MonitorState, RunState, StepOutcome } from "../api/monitors"

const MONITOR_TONES: Record<MonitorState, PillTone> = { passing: "green", failing: "red", flaky: "amber", disabled: "gray", unknown: "gray" }
const RUN_TONES: Record<RunState, PillTone> = { queued: "gray", running: "blue", passed: "green", failed: "red", cancelled: "gray", interrupted: "amber" }
const OUTCOME_TONES: Record<StepOutcome | "pending", PillTone> = {
  passed: "green",
  assertion_failed: "red",
  timeout: "red",
  unreachable: "red",
  auth_failed: "red",
  script_error: "red",
  setup_failed: "red",
  skipped: "gray",
  pending: "gray"
}

export function MonitorStatePill({ state }: { state: MonitorState }) {
  const { t } = useT("monitors")
  return <TonePill tone={MONITOR_TONES[state] ?? "gray"}>{t(`monitor_state_${state}`)}</TonePill>
}

export function RunStatePill({ state }: { state: RunState }) {
  const { t } = useT("monitors")
  return (
    <TonePill active={state === "running"} tone={RUN_TONES[state] ?? "gray"}>
      {t(`run_state_${state}`)}
    </TonePill>
  )
}

export function OutcomePill({ outcome }: { outcome: StepOutcome | null }) {
  const { t } = useT("monitors")
  const key = outcome ?? "pending"
  return <TonePill tone={OUTCOME_TONES[key] ?? "gray"}>{t(`outcome_${key}`)}</TonePill>
}
