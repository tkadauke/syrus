import { ColumnsIcon } from "../../components/ColumnsIcon"
import i18n from "../../i18n"
import { inventory, jobOwner, runOperation } from "../../routes/jobDetail/jobActions"
import { adapter, type Provider } from "../types"

// The source browser already has the authorized revision list for this file.
// Changing its comparison is a local view operation.
export default {
  source: "browser",
  commands(context) {
    const compare = jobOwner(context)?.operations.compare
    if (!compare || !compare.choices) return []
    const [id, flow] = inventory.source.compare
    const t = i18n.getFixedT(null, "jobs", "workspaceActions")
    return [
      {
        key: "compare",
        inventory: [id],
        flow,
        icon: ColumnsIcon,
        group: t("source"),
        label: t("compare"),
        aliases: [],
        target: "explicit",
        eligible: () => (jobOwner(context)?.operations.compare ? compare.disabled || true : false),
        prepare: adapter(
          () => null,
          (request) => runOperation(compare, request.targets[0].id, request)
        )
      }
    ]
  },
  async lookup(_key, query, context) {
    const compare = jobOwner(context)?.operations.compare
    if (!compare) return []
    return (compare.choices ?? []).filter((choice) => (choice.id + " " + choice.label).toLocaleLowerCase().includes(query.toLocaleLowerCase()))
  }
} satisfies Provider
