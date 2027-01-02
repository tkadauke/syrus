import { useLayoutEffect, useMemo } from "react"
import { useActionContext, useActionPublisher } from "../../actions/ActionScope"
import type { Choice, Context, Flow, Invocation, Result, Target } from "../../actions/types"

export const inventory = {
  diff: {
    addComment: [173, "form"],
    editComment: [174, "form"],
    deleteComment: [175, "confirmation"],
    resolveThread: [176, "direct"],
    reply: [177, "form"],
    submitReview: [178, "form-confirmation"],
    downloadDiff: [179, "direct"],
    permalink: [180, "direct"],
    explain: [181, "form"],
    requestRevision: [182, "form"]
  },
  source: {
    copyPath: [183, "direct"],
    copyText: [184, "direct"],
    markdown: [185, "direct"],
    discuss: [186, "form"],
    createJob: [187, "form"],
    download: [188, "direct"],
    compare: [189, "picker"]
  },
  delivery: {
    startPreview: [190, "confirmation"],
    stopPreview: [191, "confirmation"],
    copyPreview: [192, "direct"],
    previewLogs: [193, "direct"],
    deploy: [194, "protected"]
  },
  workflow: {
    followUp: [195, "form"],
    dismiss: [196, "confirmation"],
    retryReview: [197, "confirmation"],
    skipReview: [198, "protected"]
  }
} as const satisfies Record<string, Record<string, readonly [number, Flow]>>

type Group = keyof typeof inventory
type Run = (value: string, request: Invocation) => Promise<unknown> | void
export type Operation = { run: Run; disabled?: string; explicit?: boolean; choices?: Choice[] }
type Operations<G extends Group> = Partial<Record<keyof (typeof inventory)[G], Operation | false | null | undefined>>
type Owner = { account: number; focus: Target; group: Group; operations: Record<string, Operation | false | null | undefined> }

// Keep form values, source and callbacks in the mounted owner. Only its opaque
// generation crosses the Actions boundary. A remount cannot revive an old row.
const owners = new Map<string, Owner>()
export const hasJobOwner = () => owners.size > 0
let generation = 0
type Binding = { [G in Group]: [group: G, jobId: number | string, scope: unknown, operations: Operations<G>, record?: number] }[Group]
export function useJobActions(...binding: Binding) {
  const [group, jobId, scope, operations, record = 0] = binding
  const store = useActionContext()
  const signature = JSON.stringify([group, jobId, scope, record])
  const revision = useMemo(() => `${record}.${++generation}`, [signature, store])
  const focus = { type: `job_${group}`, id: String(jobId), revision }
  useLayoutEffect(() => {
    if (!store || !scope) return
    owners.set(revision, { account: store.snapshot().account, focus, group, operations })
    return () => {
      owners.delete(revision)
    }
  })
  useActionPublisher(scope ? { focus } : {})
}
export function jobOwner({ focus, account }: Context) {
  const owner = focus && owners.get(focus.revision)
  if (owner && owner.account === account && focus?.id === owner.focus.id && focus.type === owner.focus.type) return owner
}
export async function runOperation(operation: Operation, value: string, request: Invocation): Promise<Result> {
  request.signal.throwIfAborted()
  const result = await operation.run(value, request)
  return { status: result === false ? "cancelled" : "completed" }
}
export function downloadFile(url: string, name = "") {
  const link = document.createElement("a")
  link.href = url
  link.download = name
  link.click()
}
