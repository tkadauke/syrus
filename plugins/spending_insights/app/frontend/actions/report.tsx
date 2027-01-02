import { reportActions } from "@app/lib/reportActions"

const { provider, Panel } = reportActions("spending_insights", "report")
export default provider
export { Panel }
