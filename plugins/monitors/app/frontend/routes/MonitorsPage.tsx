import { useLocation } from "react-router-dom"
import { MonitorRunInspector } from "./MonitorRunInspector"
import { MonitorsOverview } from "./MonitorsOverview"

const RUN_PATH = /^\/admin\/monitors\/runs\/(\d+)\/?$/

// Single entry point for every page this plugin owns. The plugin page loader
// renders one component per registered path set without props, so the run id
// comes from the URL.
export default function MonitorsPage() {
  const location = useLocation()
  const path = location.pathname.replace(/^\/app-shell/, "") || "/"
  const match = RUN_PATH.exec(path)

  return match ? <MonitorRunInspector runId={Number(match[1])} /> : <MonitorsOverview />
}
