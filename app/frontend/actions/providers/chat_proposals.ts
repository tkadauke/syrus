import i18n from "../../i18n"
import { PencilIcon, AcceptSuggestionIcon } from "../../routes/chat/icons"
import { hasReviewHost, reviewHost } from "../../routes/chat/proposalActionHost"
import type { Provider } from "../types"

const inventory = {
  edit_proposal: 85,
  confirm_proposal: 86,
  reject_proposal: 87,
  create_batch: 88,
  confirm_group: 89,
  reject_group: 90,
  delete_group: 91,
  edit_pending: 92,
  delete_pending: 93,
  confirm_pending: 94,
  propose_job: 726,
  propose_epic: 727,
  propose_bundle: 728,
  update_context: 729,
  remove_context: 730,
  withdraw: 731,
  coding_job: 732
}

// Without a mounted owner there are no commands or server reads. A mounted
// owner always requires server discovery, including for the current chat.
export default {
  get source(): Provider["source"] {
    return hasReviewHost() ? "server" : "browser"
  },
  commands(context) {
    const open = reviewHost(context)
    if (!open) return []
    return Object.entries(inventory).map(([key, id]) => ({
      key,
      inventory: [id],
      label: i18n.t("chat:proposal_actions." + key),
      group: i18n.t(id < 100 ? "chat:proposal_actions.proposal" : "chat:proposal_actions.automation"),
      aliases: [i18n.t("chat:proposal_actions.chat")],
      icon: key.startsWith("confirm") ? AcceptSuggestionIcon : PencilIcon,
      target: (id < 100 && id !== 88) || key === "withdraw" ? "explicit" : "current",
      flow: "protected",
      eligible: (scope) => key !== "propose_epic" && reviewHost(scope) === open,
      async handoff({ targets, signal, context }) {
        if (signal.aborted || reviewHost(context) !== open) return { status: "cancelled" }
        open({ command: key, target: targets[0], account: context.account })
        return { status: "handoff" }
      }
    }))
  }
} satisfies Provider
