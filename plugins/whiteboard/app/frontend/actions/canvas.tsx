import type { ExcalidrawImperativeAPI } from "@excalidraw/excalidraw/types"
import { reportHandledError } from "@app/lib/handledErrorReporting"
import { ApiError } from "@app/api/client"
import i18n from "@app/i18n"
import { createWhiteboardSnapshot } from "@app/api/chats"
import { actionAdapter, type ActionCommand, type ActionProvider } from "@app/pluginSdk"
import { cleanWhiteboardAppState, cleanWhiteboardFiles } from "@app/routes/chat/whiteboardScene"
import { canvasFor, MAX_ELEMENTS } from "../workspaceTabs/canvasSession"

const t = (key: string) => i18n.t("whiteboard:actions." + key)
function BoardIcon({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor" aria-hidden="true">
      <rect x="2" y="3" width="20" height="14" rx="2" />
      <path d="M8 21l4-4 4 4M6 13l5-6 3 4 4-3" />
    </svg>
  )
}

// The public editor API exposes selected IDs, but not its internal selection
// expansion. Preserve scene order and include each dependent record once.
function selection(api: ExcalidrawImperativeAPI, includeDeleted = false) {
  const elements = includeDeleted ? api.getSceneElementsIncludingDeleted() : api.getSceneElements()
  const { selectedElementIds, selectedGroupIds } = api.getAppState()
  const ids = new Set<string>()
  for (const e of elements) {
    if (selectedElementIds[e.id] || e.groupIds?.some((id) => selectedGroupIds?.[id])) {
      ids.add(e.id)
      if (e.type === "text" && e.containerId) ids.add(e.containerId)
    }
  }
  for (const e of elements) if (e.frameId && ids.has(e.frameId)) ids.add(e.id)
  return elements.filter((e) => ids.has(e.id) || (e.type === "text" && e.containerId && ids.has(e.containerId)))
}

export default {
  source: "server",
  commands({ focus }) {
    const session = canvasFor(focus)
    if (!session || !focus) return []
    const { api, root, id } = session
    const state = api.getAppState()
    const elements = api.getSceneElements()
    const selected = selection(api)
    const duplicateFits = () => api.getSceneElementsIncludingDeleted().length + selection(api, true).length <= MAX_ELEMENTS
    function control(selector: string) {
      return root.querySelector<HTMLButtonElement>(selector)
    }
    const history = (key: string) => control('[data-testid="button-' + key + '"]')
    const editable = !state.viewModeEnabled && !state.editingLinearElement && !state.editingTextElement
    const hasSelection = !!selected.length || t("select")
    const nonempty = !!elements.length || t("empty")
    const command = (
      n: number,
      key: string,
      flow: "direct" | "form" | "picker" | "confirmation",
      available: boolean | string,
      run: (value: string, signal: AbortSignal) => void | Promise<void>
    ): ActionCommand => ({
      key,
      inventory: [n],
      group: i18n.t("whiteboard:whiteboard_title"),
      label: t(key),
      aliases: [],
      icon: BoardIcon,
      target: flow === "picker" ? "explicit" : "focus",
      flow,
      eligible: (ctx) => canvasFor(ctx.focus) === session && available,
      prepare: actionAdapter(
        (input) => (typeof input === "string" ? input.trim() : ""),
        async ({ targets, signal }, input) => {
          if (flow === "form" && (!input || input.length > 200)) return { status: "cancelled", message: t("invalid") }
          if (flow === "picker" && (targets[0].type !== "format" || targets[0].revision !== focus.revision || !["PNG", "SVG"].includes(targets[0].id))) {
            return { status: "cancelled", message: t("failed") }
          }
          try {
            await run(flow === "picker" ? targets[0].id : input, signal)
            return { status: "completed" }
          } catch (error) {
            if (!(error instanceof ApiError))
              reportHandledError(error, { surface: "actions", operation: key.toLowerCase(), stage: "execute", recoverability: "retryable" })
            return { status: "cancelled", message: t("failed") }
          }
        }
      )
    })
    // Excalidraw exposes history.clear() but no imperative undo, redo,
    // duplicate or delete. Use its own scoped controls and keyboard handler
    // so bindings, groups, history and the normal onChange save stay intact.
    function shortcut(key: string, code: string, modifier = true) {
      const editor = control(".excalidraw-container")
      if (!editor || editor.dispatchEvent(new KeyboardEvent("keydown", { key, code, ctrlKey: modifier, metaKey: modifier, bubbles: true, cancelable: true })))
        throw new Error()
    }
    function step(key: string) {
      const button = history(key)
      if (!button || button.disabled) throw new Error()
      button.click()
    }
    async function snapshot(kind: "manual" | "auto_clear", name?: string) {
      await createWhiteboardSnapshot(id, {
        name,
        snapshot_kind: kind,
        scene_json: { elements: [...elements], appState: cleanWhiteboardAppState(state), files: cleanWhiteboardFiles(api.getFiles()) }
      })
    }
    return [
      command(291, "snapshot", "form", true, (name) => snapshot("manual", name)),
      command(292, "rename", "form", editable, (name) => api.updateScene({ appState: { name } })),
      command(293, "export", "picker", hasSelection, async (format, signal) => {
        const { exportToBlob, exportToSvg } = await import("@excalidraw/excalidraw")
        if (signal.aborted || canvasFor(focus) !== session) throw new Error()
        const data = { elements: selected, files: api.getFiles(), appState: { exportEmbedScene: false } }
        const blob = format === "PNG" ? await exportToBlob(data) : new Blob([(await exportToSvg(data)).outerHTML], { type: "image/svg+xml" })
        if (signal.aborted || canvasFor(focus) !== session) throw new Error()
        const link = document.createElement("a")
        link.href = URL.createObjectURL(blob)
        link.download = api.getName() + "." + format.toLowerCase()
        link.click()
        setTimeout(() => URL.revokeObjectURL(link.href), 1000)
      }),
      command(294, "fit", "direct", nonempty, () => api.scrollToContent(elements, { fitToContent: true })),
      command(295, "zoomIn", "direct", !control(".zoom-in-button")?.disabled || t("limit"), () => shortcut("=", "Equal")),
      command(296, "zoomOut", "direct", !control(".zoom-out-button")?.disabled || t("limit"), () => shortcut("-", "Minus")),
      command(297, "undo", "direct", editable && (history("undo")?.disabled === false || t("noUndo")), () => step("undo")),
      command(298, "redo", "direct", editable && (history("redo")?.disabled === false || t("noRedo")), () => step("redo")),
      command(299, "duplicate", "direct", editable && (duplicateFits() ? hasSelection : t("limit")), () => {
        if (!duplicateFits()) throw new Error()
        session.duplicate(() => shortcut("d", "KeyD"))
      }),
      command(300, "delete", "confirmation", editable && hasSelection, () => shortcut("Delete", "Delete", false)),
      command(301, "clear", "confirmation", editable && nonempty, async (_, signal) => {
        await snapshot("auto_clear")
        if (signal.aborted || canvasFor(focus) !== session) throw new Error()
        api.updateScene({ elements: [], appState: { selectedElementIds: {} }, captureUpdate: "IMMEDIATELY" })
      })
    ]
  }
} satisfies ActionProvider
