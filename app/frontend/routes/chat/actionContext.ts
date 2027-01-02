import { useLayoutEffect } from "react"
import { useActionPublisher } from "../../actions/ActionScope"
import type { Target } from "../../actions/types"
import type { ChatPayload } from "../../api/chats"
import type { WorkspaceTab } from "./workspaceTabs"

type Workspace = {
  payload: ChatPayload
  tabs: WorkspaceTab[]
  open(tab: WorkspaceTab): void
  bookmarks(): void
  find(): void
  refresh(key: string, path?: string): void
}

const mounted = new Map<Target, Workspace>()

export function chatWorkspace(target?: Target) {
  const matches = [...mounted].filter(([item]) => item.id === target?.id && item.revision === target.revision && target.type === "chat")
  return matches.length === 1 ? matches[0][1] : undefined
}

export function useChatActions(workspace: Workspace) {
  const { payload, tabs } = workspace
  const { chat } = payload
  const revision = payload.action_revision?.replace(/^[^|]+/, String(chat.entity_revision))
  const target = revision ? { type: "chat", id: String(chat.id), revision } : undefined
  useLayoutEffect(() => {
    if (!target) return
    mounted.set(target, workspace)
    // Optional tab owners ask only for tab identities and labels, never transcript data.
    function onRequest(event: Event) {
      const request = (event as CustomEvent<{ target: Target; tab?: WorkspaceTab; receive: (tabs: WorkspaceTab[], labels: Record<string, string>) => void }>)
        .detail
      if (chatWorkspace(request.target) !== workspace) return
      if (request.tab && tabs.includes(request.tab)) workspace.open(request.tab)
      request.receive([...tabs], Object.fromEntries(payload.preview_panels.map((panel) => [`preview:${panel.id}`, panel.title])))
    }
    window.addEventListener("syrus:chat-workspace", onRequest)
    return () => {
      mounted.delete(target)
      window.removeEventListener("syrus:chat-workspace", onRequest)
    }
  })
  useActionPublisher(target ? { current: target } : {})
}
