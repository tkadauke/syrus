import { useLayoutEffect, useId } from "react"
import { useActionContext } from "../../actions/ActionScope"
import type { Target } from "../../actions/types"

export type PreviewSession = {
  chat: string
  panel: number
  version: number
  history: "pending" | "error" | "success"
  versions: readonly number[]
  revision: string
  exportUrl: string
  select(version: number): void
  compare(version: number): void
  toggleMobile(): void
  refresh(): Promise<void>
}

// Keep frame credentials and preview URLs out of the Actions context.
const mounted = new Map<string, PreviewSession>()

export function previewFor(target?: Target) {
  if (target?.type !== "chat_preview") return
  const matches = [...mounted].filter(([, session]) => String(session.panel) === target.id && session.revision === target.revision)
  if (matches.length !== 1) return
  const [mount, session] = matches[0]
  return { ...session, mount }
}

export function usePreviewSession(session: PreviewSession | null) {
  const mount = useId()
  useLayoutEffect(() => {
    if (!session) return
    mounted.set(mount, session)
    return () => {
      mounted.delete(mount)
    }
  }, [mount, session])
  // Republish when history settles without changing the server's revision.
  const context = useActionContext()
  const panel = session?.panel
  const revision = session?.revision
  const historyKey = JSON.stringify([session?.history, session?.versions])
  useLayoutEffect(() => {
    if (panel && revision) return context?.publish({ focus: { type: "chat_preview", id: String(panel), revision } })
  }, [context, panel, revision, historyKey])
}
