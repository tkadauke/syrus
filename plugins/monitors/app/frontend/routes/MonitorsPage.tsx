import { MonitorActionPage } from "./MonitorActionPage"
import { useLocation } from "react-router-dom"
import { MonitorEditorPage } from "./MonitorEditorPage"
import MonitorFailuresPage from "./MonitorFailuresPage"
import { MonitorDetailPage } from "./MonitorDetailPage"
import { MonitorModulesPage } from "./MonitorModulesPage"
import { MonitorRunInspector } from "./MonitorRunInspector"
import { MonitorsOverview } from "./MonitorsOverview"
import { MonitorTargetsPage } from "./MonitorTargetsPage"
import { MonitorTemplatesPage } from "./MonitorTemplatesPage"

const RUN_PATH = /^\/monitors\/runs\/(\d+)\/?$/
const EDIT_PATH = /^\/monitors\/(\d+)\/edit\/?$/
const MONITOR_PATH = /^\/monitors\/(\d+)\/?$/

// Single entry point for every page this plugin owns. The plugin page loader
// renders one component per registered path set without props, so the run id
// comes from the URL.
export default function MonitorsPage() {
  const location = useLocation()
  const path = location.pathname.replace(/^\/app-shell/, "").replace(/^\/admin(?=\/monitors(?:\/|$))/, "") || "/"
  if (path === "/monitors" && new URLSearchParams(location.search).has("command")) return <MonitorActionPage key={location.search} />
  const run = RUN_PATH.exec(path)
  if (run) return <MonitorRunInspector runId={Number(run[1])} />

  if (/^\/monitors\/new\/?$/.test(path)) return <MonitorEditorPage />
  if (/^\/monitors\/(?:failures|incidents)\/?$/.test(path)) return <MonitorFailuresPage />
  const targets = /^\/monitors\/targets(?:\/([1-9]\d*))?\/?$/.exec(path)
  if (targets) return <MonitorTargetsPage key={path} selectedId={targets[1]} />
  const modules = /^\/monitors\/modules(?:\/([1-9]\d*))?\/?$/.exec(path)
  if (modules) return <MonitorModulesPage key={path} selectedId={modules[1]} />
  if (/^\/monitors\/templates\/?$/.test(path)) return <MonitorTemplatesPage />
  const edit = EDIT_PATH.exec(path)
  if (edit) return <MonitorEditorPage monitorId={Number(edit[1])} />

  const monitor = MONITOR_PATH.exec(path)
  return monitor ? <MonitorDetailPage monitorId={Number(monitor[1])} /> : <MonitorsOverview />
}
