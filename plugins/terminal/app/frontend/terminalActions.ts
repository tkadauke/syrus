import { useLayoutEffect } from "react"
import type { Terminal } from "xterm"
import { useActionPublisher } from "@app/actions/ActionScope"
import type { TerminalSessionRecord } from "./api/terminal"

export type Workspace = {
  session?: TerminalSessionRecord
  terminal?: Terminal
  split: boolean
  openPicker(): void
  openSplit(): void
  openForm(form: "rename" | "find"): void
  refresh(): Promise<void>
}

// Keep the emulator and callbacks out of serialized Actions context.
const workspaces = new Set<Workspace>()
export function workspace() {
  return workspaces.size === 1 ? [...workspaces][0] : undefined
}

export function useTerminalActions(owner: Workspace) {
  const session = owner.session
  useLayoutEffect(() => {
    workspaces.add(owner)
    return () => {
      workspaces.delete(owner)
    }
  }, [owner])
  useActionPublisher({
    current: { type: "terminal_workspace", id: "workspace", revision: owner.split ? "split" : "single" },
    focus: session?.revision && !session.managed && !session.finished_at ? { type: "terminal", id: String(session.id), revision: session.revision } : undefined
  })
}
