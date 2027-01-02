import { useLayoutEffect, useState, type RefObject } from "react"
import type { ExcalidrawImperativeAPI } from "@excalidraw/excalidraw/types"
import { useActionPublisher, type ActionTarget } from "@app/pluginSdk"
import { newElementId } from "@app/routes/chat/whiteboardScene"

type Session = { api: ExcalidrawImperativeAPI; root: HTMLElement; id: string; signature: string }
const sessions = new Map<string, Session>()

// Selection isn't part of the persisted scene. Retire prepared commands even
// when only the selected IDs change, and check the live editor again on use.
function signature(api: ExcalidrawImperativeAPI) {
  const state = api.getAppState()
  return JSON.stringify([
    api.getSceneElements().map((e) => [e.id, e.version, e.versionNonce]),
    state.selectedElementIds,
    state.name,
    state.zoom.value,
    state.viewModeEnabled,
    state.editingTextElement?.id,
    state.editingLinearElement?.elementId
  ])
}

export function canvasFor(target?: ActionTarget) {
  if (target?.type !== "whiteboard") return
  const session = sessions.get(target.revision)
  if (session && session.id === target.id && session.root.isConnected && signature(session.api) === session.signature) return session
}

export function useCanvasSession(id: string, api: ExcalidrawImperativeAPI | null, container: RefObject<HTMLDivElement | null>) {
  const [focus, setFocus] = useState<ActionTarget>()
  useLayoutEffect(() => {
    const root = container.current
    if (!api?.getSceneElements || !root) return
    let revision = ""
    let previous = ""
    function refresh() {
      if (!api || !root) return
      const next = signature(api)
      if (next === previous) return
      previous = next
      sessions.delete(revision)
      revision = newElementId()
      sessions.set(revision, { api, root, id, signature: next })
      setFocus({ type: "whiteboard", id, revision })
    }
    refresh()
    const unsubscribe = api.onChange(refresh)
    return () => {
      unsubscribe()
      sessions.delete(revision)
    }
  }, [id, api, container])
  useActionPublisher(focus ? { focus } : {})
}
