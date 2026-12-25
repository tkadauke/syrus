import { useLocation } from "react-router-dom"
import { MonitorIncidentsPage } from "./MonitorIncidentsPage"
import { MonitorEditorPage } from "./MonitorEditorPage"
import { MonitorDetailPage } from "./MonitorDetailPage"
import { MonitorModulesPage } from "./MonitorModulesPage"
import { MonitorRunInspector } from "./MonitorRunInspector"
import { MonitorsOverview } from "./MonitorsOverview"
import { MonitorTargetsPage } from "./MonitorTargetsPage"

const RUN_PATH = /^\/admin\/monitors\/runs\/(\d+)\/?$/
const EDIT_PATH = /^\/admin\/monitors\/(\d+)\/edit\/?$/
const MONITOR_PATH = /^\/admin\/monitors\/(\d+)\/?$/

// Single entry point for every page this plugin owns. The plugin page loader
// renders one component per registered path set without props, so the run id
// comes from the URL.
export default function MonitorsPage() {
  const location = useLocation()
  const path = location.pathname.replace(/^\/app-shell/, "") || "/"
  const run = RUN_PATH.exec(path)
  if (run) return <MonitorRunInspector runId={Number(run[1])} />

  if (/^\/admin\/monitors\/new\/?$/.test(path)) return <MonitorEditorPage />
  if (/^\/admin\/monitors\/incidents\/?$/.test(path)) return <MonitorIncidentsPage />
  if (/^\/admin\/monitors\/targets\/?$/.test(path)) return <MonitorTargetsPage />
  if (/^\/admin\/monitors\/modules\/?$/.test(path)) return <MonitorModulesPage />
  const edit = EDIT_PATH.exec(path)
  if (edit) return <MonitorEditorPage monitorId={Number(edit[1])} />

  const monitor = MONITOR_PATH.exec(path)
  return monitor ? <MonitorDetailPage monitorId={Number(monitor[1])} /> : <MonitorsOverview />
}
