import type { NavigateFunction } from "react-router-dom"
import { createEmptyChat, uploadChatAttachment } from "../api/chats"
import { withRoutePrefix, routePrefix } from "../lib/routing"
import { setDraftAttachments } from "../routes/chat/attachmentDraftStore"
import { CHAT_DRAFT_KEY_PREFIX } from "../routes/chat/constants"
import type { Invocation, Result } from "./types"

export const quoteText = (text: string) => text.replace(/^/gm, "> ") + "\n\n"

export async function newChatDraft(navigate: NavigateFunction, request: Invocation, draft: string | File): Promise<Result> {
  request.signal.throwIfAborted()
  const created = await createEmptyChat(null)
  request.signal.throwIfAborted()
  const id = String(created.chat.id)
  if (typeof draft === "string") {
    localStorage.setItem(CHAT_DRAFT_KEY_PREFIX + id, draft)
  } else {
    const attachment = await uploadChatAttachment(id, draft)
    request.signal.throwIfAborted()
    setDraftAttachments(id, [{ id: attachment.id, name: attachment.name, mimeType: attachment.mime_type, size: attachment.size, url: attachment.url }])
  }
  navigate(withRoutePrefix(created.redirect_to, routePrefix(request.context.route)))
  return { status: "handoff" }
}
