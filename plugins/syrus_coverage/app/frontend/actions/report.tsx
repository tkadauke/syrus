import { reportActions } from "@app/lib/reportActions"

const { provider, Panel } = reportActions("syrus_coverage", "report")
export default provider
export { Panel }
