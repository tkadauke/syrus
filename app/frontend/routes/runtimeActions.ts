import { useLayoutEffect } from "react"
import { useActionPublisher } from "../actions/ActionScope"
import { RUNTIME_SESSION_ACTIVE_STATES, type RuntimeSession } from "../api/chats"

export function runtimeTarget(chatId: string | number, session: RuntimeSession) {
  const revision = [chatId, session.provider_key, session.state, session.active_agent_input_lease?.id, session.active_user_input_lease?.id].join(":")
  return { type: "runtime", id: String(session.id), revision }
}

type Panel = { chatId: string | number; session: RuntimeSession; update: (session: RuntimeSession) => void }
const panels = new Set<Panel>()
export function runtimePanel() {
  return panels.size === 1 ? [...panels][0] : undefined
}
export function useRuntimeActions(panel: Panel) {
  useLayoutEffect(() => {
    panels.add(panel)
    return () => {
      panels.delete(panel)
    }
  }, [panel])
  useActionPublisher(RUNTIME_SESSION_ACTIVE_STATES.includes(panel.session.state) ? { focus: runtimeTarget(panel.chatId, panel.session) } : {})
}
