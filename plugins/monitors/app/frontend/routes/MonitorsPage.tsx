import { useLocation } from "react-router-dom"
import { MonitorDetailPage } from "./MonitorDetailPage"
import { MonitorRunInspector } from "./MonitorRunInspector"
import { MonitorsOverview } from "./MonitorsOverview"

const RUN_PATH = /^\/admin\/monitors\/runs\/(\d+)\/?$/
const MONITOR_PATH = /^\/admin\/monitors\/(\d+)\/?$/

// Single entry point for every page this plugin owns. The plugin page loader
// renders one component per registered path set without props, so the run id
// comes from the URL.
export default function MonitorsPage() {
  const location = useLocation()
  const path = location.pathname.replace(/^\/app-shell/, "") || "/"
  const run = RUN_PATH.exec(path)
  if (run) return <MonitorRunInspector runId={Number(run[1])} />

  const monitor = MONITOR_PATH.exec(path)
  return monitor ? <MonitorDetailPage monitorId={Number(monitor[1])} /> : <MonitorsOverview />
}
