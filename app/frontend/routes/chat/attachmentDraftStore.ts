import type { ChatComposeAttachment } from "./composeTypes"

// In-progress attachment references live in a module-level map. That's enough
// to survive the two
// remounts that were silently discarding them:
//   - crossing the mobile/desktop breakpoint mid-session, where ChatWorkspace
//     renders an entirely different JSX branch and React remounts the
//     ChatColumn/Compose subtree
//   - navigating away from the chat route and back, which unmounts the whole
//     chat tree
// A plain module-level Map survives both because neither unmounts the JS
// module, only the React tree. Session storage additionally preserves uploaded
// attachment references across a temporary web-view reload without retaining
// them beyond the browser session.
const draftAttachmentsByChatId = new Map<string, ChatComposeAttachment[]>()
const storageKey = (chatId: string) => `syrus.chat.attachment-draft.${chatId}`

export function getDraftAttachments(chatId: string): ChatComposeAttachment[] {
  const cached = draftAttachmentsByChatId.get(chatId)
  if (cached) return cached
  try {
    const stored = window.sessionStorage.getItem(storageKey(chatId))
    if (!stored) return []
    const attachments = JSON.parse(stored) as ChatComposeAttachment[]
    draftAttachmentsByChatId.set(chatId, attachments)
    return attachments
  } catch {
    // handled-error-expected: storage can be unavailable in hardened browser modes.
    return []
  }
}

export function setDraftAttachments(chatId: string, attachments: ChatComposeAttachment[]): void {
  if (attachments.length === 0) {
    draftAttachmentsByChatId.delete(chatId)
    try {
      window.sessionStorage.removeItem(storageKey(chatId))
    } catch {
      // handled-error-expected: storage can be unavailable in hardened browser modes.
    }
    return
  }

  draftAttachmentsByChatId.set(chatId, attachments)
  try {
    window.sessionStorage.setItem(storageKey(chatId), JSON.stringify(attachments))
  } catch {
    // handled-error-expected: storage can be unavailable in hardened browser modes.
  }
}

export function clearDraftAttachments(chatId: string): void {
  setDraftAttachments(chatId, [])
}

// Test-only: the module-level map otherwise outlives any single test (by
// design — that's what makes it survive a remount), so specs that attach a
// draft must reset it or leak state into later specs reusing the same chat id.
export function __resetDraftAttachmentsForTests(): void {
  for (const chatId of draftAttachmentsByChatId.keys()) {
    try {
      window.sessionStorage.removeItem(storageKey(chatId))
    } catch {
      // handled-error-expected: storage can be unavailable in hardened browser modes.
    }
  }
  draftAttachmentsByChatId.clear()
}

export function __dropDraftAttachmentMemoryForTests(): void {
  draftAttachmentsByChatId.clear()
}
