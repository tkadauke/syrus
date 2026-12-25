import { useLocation } from "react-router-dom"
import { MonitorDetailPage } from "./MonitorDetailPage"
import { MonitorEditorPage } from "./MonitorEditorPage"
import { MonitorRunInspector } from "./MonitorRunInspector"
import { MonitorsOverview } from "./MonitorsOverview"
import { MonitorTargetsPage } from "./MonitorTargetsPage"

const RUN_PATH = /^\/monitors\/runs\/(\d+)\/?$/
const MONITOR_PATH = /^\/monitors\/(\d+)\/?$/
const EDIT_PATH = /^\/monitors\/(\d+)\/edit\/?$/
const NEW_PATH = /^\/monitors\/new\/?$/
const TARGETS_PATH = /^\/monitors\/targets\/?$/

// Single entry point for every page this plugin owns. The plugin page loader
// renders one component per registered path set without props, so the run id
// comes from the URL.
export default function MonitorsPage() {
  const location = useLocation()
  const path = location.pathname.replace(/^\/app-shell/, "") || "/"
  const run = RUN_PATH.exec(path)
  if (run) return <MonitorRunInspector runId={Number(run[1])} />

  if (NEW_PATH.test(path)) return <MonitorEditorPage monitorId={null} />
  if (TARGETS_PATH.test(path)) return <MonitorTargetsPage />
  const edit = EDIT_PATH.exec(path)
  if (edit) return <MonitorEditorPage monitorId={Number(edit[1])} />

  const monitor = MONITOR_PATH.exec(path)
  return monitor ? <MonitorDetailPage monitorId={Number(monitor[1])} /> : <MonitorsOverview />
}
