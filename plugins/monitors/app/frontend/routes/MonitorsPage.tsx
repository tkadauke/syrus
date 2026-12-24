import { useLocation } from "react-router-dom"
<<<<<<< HEAD
import { MonitorEditorPage } from "./MonitorEditorPage"
import { MonitorIncidentsPage } from "./MonitorIncidentsPage"
import { MonitorDetailPage } from "./MonitorDetailPage"
import { MonitorModulesPage } from "./MonitorModulesPage"
=======
import { MonitorDetailPage } from "./MonitorDetailPage"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
import { MonitorRunInspector } from "./MonitorRunInspector"
import { MonitorsOverview } from "./MonitorsOverview"
import { MonitorTargetsPage } from "./MonitorTargetsPage"

<<<<<<< HEAD
const RUN_PATH = /^\/monitors\/runs\/(\d+)\/?$/
const EDIT_PATH = /^\/monitors\/(\d+)\/edit\/?$/
const MONITOR_PATH = /^\/monitors\/(\d+)\/?$/
=======
const RUN_PATH = /^\/admin\/monitors\/runs\/(\d+)\/?$/
const MONITOR_PATH = /^\/admin\/monitors\/(\d+)\/?$/
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)

// Single entry point for every page this plugin owns. The plugin page loader
// renders one component per registered path set without props, so the run id
// comes from the URL.
export default function MonitorsPage() {
  const location = useLocation()
  const path = location.pathname.replace(/^\/app-shell/, "") || "/"
  const run = RUN_PATH.exec(path)
  if (run) return <MonitorRunInspector runId={Number(run[1])} />

<<<<<<< HEAD
  if (/^\/monitors\/new\/?$/.test(path)) return <MonitorEditorPage />
  if (/^\/monitors\/incidents\/?$/.test(path)) return <MonitorIncidentsPage />
  if (/^\/monitors\/targets\/?$/.test(path)) return <MonitorTargetsPage />
  if (/^\/monitors\/modules\/?$/.test(path)) return <MonitorModulesPage />
  const edit = EDIT_PATH.exec(path)
  if (edit) return <MonitorEditorPage monitorId={Number(edit[1])} />

=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
  const monitor = MONITOR_PATH.exec(path)
  return monitor ? <MonitorDetailPage monitorId={Number(monitor[1])} /> : <MonitorsOverview />
}
