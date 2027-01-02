import { useLayoutEffect, useRef } from "react"
import { useActionContext } from "@app/actions/ActionScope"
import type { Choice, Context, Result, Target } from "@app/actions/types"

export type ReviewControl = {
  key: string
  inventory: number
  target?: "current" | "focus"
  label: string
  disabled?: string
  run: (reviewer?: string) => Result | Promise<Result>
  reviewers?: { id: string; label: string }[]
}

type Workspace = { group: string; controls: ReviewControl[] }
const mounted = new Map<string, { account: number; route: string; type: string; id: string; read: () => Workspace }>()
let sequence = 0

// Only the opaque mount revision crosses the Actions boundary. A changed
// selection, diff or comment list retires even already prepared operations.
export function useReviewActions(field: "current" | "focus", id: string, revision: string, workspace: Workspace, enabled: boolean) {
  const store = useActionContext()
  const latest = useRef(workspace)
  useLayoutEffect(() => {
    latest.current = workspace
  })
  useLayoutEffect(() => {
    if (!enabled || !store?.snapshot().plugins.includes("review_workspace")) return
    const { account, route } = store.snapshot()
    const target = { type: field === "current" ? "review_workspace" : "review_diff", id, revision: String(++sequence) }
    mounted.set(target.revision, { account, route, type: target.type, id, read: () => latest.current })
    const remove = store.publish({ [field]: target })
    return () => {
      mounted.delete(target.revision)
      remove()
    }
  }, [enabled, field, store, id, revision])
}

function resolve({ account, route }: Context, target: Target) {
  const owner = mounted.get(target.revision)
  if (owner && owner.type === target.type && owner.id === target.id && owner.account === account && owner.route === route) return owner.read()
}

export function reviewWorkspace(context: Context) {
  const { current, focus } = context
  if (!context.plugins.includes("review_workspace") || current?.type !== "review_workspace") return
  const queue = resolve(context, current)
  if (!queue) return
  const detail = focus?.type === "review_diff" && focus.id === current.id ? resolve(context, focus) : undefined
  return { group: queue.group, controls: [...queue.controls, ...(detail?.controls ?? [])] }
}

export function reviewerChoices(control: ReviewControl, context: Context): Choice[] {
  return (control.reviewers ?? []).map(({ id, label }) => ({ type: "reviewer", id, label, revision: context.focus!.revision }))
}
