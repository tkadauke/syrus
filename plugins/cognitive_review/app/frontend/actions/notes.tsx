import i18n from "@app/i18n"
import { getJson, postJson } from "@app/api/client"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult } from "@app/pluginSdk"
import { ownerWorkflow } from "@app/actions/ownerWorkflow"
import { ColumnsIcon as Icon } from "@app/components/ColumnsIcon"
import { createRoot } from "react-dom/client"
import { acknowledgeCognitiveReviewNote, startCognitiveReviewNoteDiscussion } from "../api/cognitiveReviewNotes"
import { ReviewNoteDiscussionDialog, type CognitiveReviewNote } from "../review_annotations/note_panel"

const t = (key: string) => i18n.t("cognitive_review:commands." + key)

const { available, open } = ownerWorkflow("cognitive_review.notes")

function promptForNote(signal: AbortSignal, note: CognitiveReviewNote, reply: boolean) {
  return new Promise<string | null>((resolve) => {
    const root = createRoot(document.createElement("div"))
    const cancel = () => finish(null)
    function finish(message: string | null) {
      signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve(message)
    }
    signal.addEventListener("abort", cancel, { once: true })
    root.render(
      <ReviewNoteDiscussionDialog
        target={note.path + ":" + note.start_line + " · " + note.title}
        reply={reply}
        error={null}
        isPending={false}
        onClose={cancel}
        onSubmit={finish}
      />
    )
  })
}

async function perform(request: ActionInvocation, key: string): Promise<ActionResult> {
  const [jobId, noteId] = request.targets[0].id.split(":").map(Number)
  const guard = { action_account: request.context.account, action_revision: request.targets[0].revision }
  const stale = { status: "cancelled", message: t("stale") } as const
  if (!(await available(request, key))) return stale
  if (key === "acknowledge") {
    await acknowledgeCognitiveReviewNote(jobId, noteId, guard)
  } else {
    const { note } = await getJson<{ note: CognitiveReviewNote & { id: number } }>(`/api/v1/app/jobs/${jobId}/review_notes/${noteId}`)
    if (request.signal.aborted || note.id !== noteId || note.job_id !== jobId) return stale
    const reply = key === "reply"
    const message = note.state === "discussed" && !reply ? undefined : await promptForNote(request.signal, note, reply)
    if (message === null) return { status: "cancelled" }
    if (!(await available(request, key))) return stale
    if (!reply) {
      const chat = await startCognitiveReviewNoteDiscussion(jobId, noteId, message, guard)
      return request.signal.aborted ? stale : open(request, chat.redirect_to)
    }
    if (!message) return { status: "cancelled" }
    await postJson(`/api/v1/app/jobs/${jobId}/review_notes/${noteId}/reply`, { body: message, ...guard })
  }
  return { status: "completed", message: t(key === "acknowledge" ? "acknowledged" : "draft"), invalidate: ["jobs"] }
}

export default {
  source: "server",
  commands({ current }) {
    function command(id: number, key: string, flow: "direct" | "form"): ActionCommand {
      return {
        key,
        inventory: [id],
        label: t(key),
        group: t("group"),
        aliases: [],
        icon: Icon,
        flow,
        target: current?.type === "review_note" ? "current" : "explicit",
        eligible: () => true,
        prepare: actionAdapter(
          () => null,
          (request) => perform(request, key)
        )
      }
    }
    return [command(409, "acknowledge", "direct"), command(410, "discuss", "form"), command(411, "reply", "form")]
  }
} satisfies ActionProvider
