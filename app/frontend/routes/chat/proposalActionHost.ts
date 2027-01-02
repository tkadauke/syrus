import type { Context, Target } from "../../actions/types"

export type ReviewRequest = { command: string; target: Target; account: number }
type Host = (request: ReviewRequest) => void
const hosts = new Map<string, Host>()

export function mountReview(chatId: string, open: Host) {
  hosts.set(chatId, open)
  return () => {
    if (hosts.get(chatId) === open) hosts.delete(chatId)
  }
}

export function reviewHost(context: Context) {
  return context.current?.type === "chat" ? hosts.get(context.current.id) : undefined
}

export function hasReviewHost() {
  return hosts.size > 0
}
