import { useLayoutEffect } from "react"
import { useActionPublisher } from "../../actions/ActionScope"
import type { ChatWalkthroughMedia } from "../../api/chats"

type Composer = {
  chatId: number
  retryPath?: string
  failed?: ChatWalkthroughMedia
  busy: boolean
  start(): void
  retried(id: number): void
}
const composers = new Set<Composer>()
export function walkthroughComposer() {
  return composers.size === 1 ? [...composers][0] : undefined
}
export function useWalkthroughActions(owner: Composer | null) {
  useLayoutEffect(() => {
    if (!owner) return
    composers.add(owner)
    return () => {
      composers.delete(owner)
    }
  }, [owner])
  const failed = owner?.failed
  useActionPublisher(
    !owner
      ? {}
      : {
          current: failed?.action_revision
            ? { type: "walkthrough", id: String(failed.id), revision: failed.action_revision }
            : { type: "chat", id: String(owner.chatId), revision: owner.busy ? "busy" : "ready" }
        }
  )
}
