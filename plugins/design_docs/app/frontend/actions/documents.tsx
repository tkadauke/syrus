import i18n from "i18next"
import { actionAdapter, type ActionCommand, type ActionProvider } from "@app/pluginSdk"
import { activeEditor } from "../components/documentContext"
import { runDocumentAction, type DocumentCommand } from "../components/documentWorkflows"

function DocumentIcon({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden>
      <path d="M5 3h10l4 4v14H5zM9 11h6M9 15h6M14 3v5h5" />
    </svg>
  )
}

const commands: [DocumentCommand, number, Exclude<ActionCommand["flow"], "protected">, string?][] = [
  ["new", 277, "form"],
  ["edit", 278, "form"],
  ["preview", 279, "form"],
  ["compare", 280, "picker"],
  ["comment", 281, "form"],
  ["resolve", 282, "direct", "design_doc_thread"],
  ["suggest", 283, "form"],
  ["accept", 284, "confirmation", "design_doc_suggestion"],
  ["reject", 285, "confirmation", "design_doc_suggestion"],
  ["preferences", 286, "form"],
  ["copy", 287, "direct", "design_doc_section"],
  ["jobs", 288, "form", "design_doc_section"],
  ["discuss", 289, "form"],
  ["export", 290, "direct"]
]

export default {
  source: "server",
  commands(context) {
    const t = i18n.getFixedT(null, "design_docs")
    const current = context.current?.type === "design_doc" ? context.current : undefined
    return commands.map(([key, id, flow, focus]): ActionCommand => ({
      key,
      inventory: [id],
      flow,
      icon: DocumentIcon,
      label: t("actions." + key),
      group: t(key === "new" ? "actions.document" : "actions.doc"),
      aliases: [t("title")],
      target: key === "new" ? "global" : focus ? (context.focus?.type === focus ? "focus" : "explicit") : current ? "current" : "explicit",
      eligible: () => {
        if (focus && !current) return false
        if (current && !["preview", "new", "preferences"].includes(key) && activeEditor(current.id)?.busy) return t("actions.busy")
        return true
      },
      prepare: actionAdapter(
        () => null,
        (request) => runDocumentAction(key, request)
      )
    }))
  }
} satisfies ActionProvider
