import { useEffect } from "react"
import { useQueryClient, type QueryClient } from "@tanstack/react-query"
import { getAppConsumer } from "@app/lib/actionCable"
import { isInFlight, type InFlightPayload, type MonitorRunEvent, type RunSummary } from "./monitors"

export const MONITORS_QUERY_KEY = ["monitors"] as const

// Folds one live run update into what the views already hold: the in-flight
// list gains, updates or loses the run, the monitors list refetches when a run
// starts or ends (its state, last run and pass rate may have changed), and an
// open run inspector refetches so each recorded step appears as it lands.
export function applyMonitorRunEvent(queryClient: QueryClient, event: MonitorRunEvent) {
  if (event?.type !== "run" || !event.run) return

  const run = event.run
  const previous = queryClient.getQueryData<InFlightPayload>([...MONITORS_QUERY_KEY, "in_flight"])?.runs.find((candidate) => candidate.id === run.id)
  queryClient.setQueryData<InFlightPayload>([...MONITORS_QUERY_KEY, "in_flight"], (current) => {
    if (!current) return current
    return { ...current, runs: mergeRun(current.runs, run) }
  })
  void queryClient.invalidateQueries({ queryKey: [...MONITORS_QUERY_KEY, "run", run.id] })
  // A step result changes neither state, so only a run that was not yet seen
  // in this state moves the list.
  if (previous?.state !== run.state) void queryClient.invalidateQueries({ queryKey: [...MONITORS_QUERY_KEY, "list"] })
}

function mergeRun(runs: RunSummary[], run: RunSummary) {
  const others = runs.filter((candidate) => candidate.id !== run.id)
  if (!isInFlight(run.state)) return others

  const existing = runs.findIndex((candidate) => candidate.id === run.id)
  if (existing === -1) return [...others, run]
  return runs.map((candidate) => (candidate.id === run.id ? run : candidate))
}

// Subscribes to run progress for as long as the component is mounted.
export function useMonitorRunEvents() {
  const queryClient = useQueryClient()

  useEffect(() => {
    const subscription = getAppConsumer().subscriptions.create(
      { channel: "MonitorsChannel" },
      {
        received(data: unknown) {
          applyMonitorRunEvent(queryClient, data as MonitorRunEvent)
        }
      }
    )
    return () => subscription.unsubscribe()
  }, [queryClient])
}
