import { useEffect, useRef } from "react"
import { getAppConsumer } from "@app/lib/actionCable"
import type { LiveEvent } from "../api/monitors"

// Subscribes to MonitorsChannel: every run executing now, or one run's
// progress when `runId` is given. The latest handler is always the one called,
// so callers can pass an inline function without resubscribing.
export function useMonitorsLive(onEvent: (event: LiveEvent) => void, runId?: number) {
  const handler = useRef(onEvent)
  handler.current = onEvent

  useEffect(() => {
    const subscription = getAppConsumer().subscriptions.create(runId ? { channel: "MonitorsChannel", run_id: runId } : { channel: "MonitorsChannel" }, {
      received(data: unknown) {
        handler.current(data as LiveEvent)
      }
    })
    return () => subscription.unsubscribe()
  }, [runId])
}
