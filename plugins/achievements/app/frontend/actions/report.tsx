import { reportActions } from "@app/lib/reportActions"

const { provider, Panel } = reportActions("achievements", "report", "server")
export default provider
export { Panel }
