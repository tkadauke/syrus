import { useLayoutEffect, useRef } from "react"
import { useLocation, useNavigate, type NavigateFunction, type NavigateOptions, type To } from "react-router-dom"
import { useActionContext } from "./ActionScope"
import { ActionIcon, actionLabel } from "./chatTargets"
import { adapter, type Command, type Context, type Invocation, type Result } from "./types"
import { routePrefix, withRoutePrefix } from "../lib/routing"

type SelectionSource = { anchor: Node; offset: number; end: Node; endOffset: number; text: string; valid(): boolean; restore(): void }
type Destination = (text: string, navigate: NavigateFunction, request: Invocation) => Promise<Result>
const captures = new Map<string, SelectionSource & { remember(): void; navigate: NavigateFunction; account: number; route: string }>()

function capture(): SelectionSource | undefined {
  const field = document.activeElement
  if (field instanceof HTMLTextAreaElement || field instanceof HTMLInputElement) {
    if (field instanceof HTMLInputElement && !["text", "search", "url", "tel"].includes(field.type)) return
    const start = field.selectionStart
    const end = field.selectionEnd
    if (start == null || end == null) return
    const text = field.value.slice(start, end)
    return {
      text,
      anchor: field,
      offset: start,
      end: field,
      endOffset: end,
      valid: () => field.isConnected && field.value.slice(start, end) === text,
      restore: () => {
        field.focus()
        field.setSelectionRange(start, end)
      }
    }
  }
  const selection = window.getSelection()
  if (!selection || selection.rangeCount !== 1 || selection.isCollapsed) return
  const range = selection.getRangeAt(0).cloneRange()
  const text = range.toString()
  return {
    text,
    anchor: range.startContainer,
    offset: range.startOffset,
    end: range.endContainer,
    endOffset: range.endOffset,
    valid: () => range.commonAncestorContainer.isConnected && range.toString() === text,
    restore: () => {
      selection.removeAllRanges()
      selection.addRange(range)
    }
  }
}

// Keep a single return point in the mounted shell. Resolve only the same DOM
// path on the same history entry, and verify the text before changing focus.
function locate(node: Node) {
  const indexes: number[] = []
  while (node.parentNode && !(node instanceof Element && node.id)) {
    indexes.unshift(Array.prototype.indexOf.call(node.parentNode.childNodes, node))
    node = node.parentNode
  }
  const id = node instanceof Element ? node.id : ""
  return () => indexes.reduce<Node | null>((parent, index) => parent?.childNodes[index] ?? null, id ? document.getElementById(id) : document)
}

function returnPoint({ anchor, end, offset, endOffset, text }: SelectionSource) {
  const startNode = locate(anchor)
  const endNode = locate(end)
  const fieldType = anchor instanceof HTMLTextAreaElement || anchor instanceof HTMLInputElement ? anchor.type : null
  return () => {
    const start = startNode()
    const finish = endNode()
    if (!start || !finish) return
    if (fieldType) {
      if (
        (start instanceof HTMLTextAreaElement || start instanceof HTMLInputElement) &&
        start.type === fieldType &&
        start.value.slice(offset, endOffset) === text
      ) {
        start.focus()
        start.setSelectionRange(offset, endOffset)
        return true
      }
      return
    }
    if (offset > (start.nodeValue?.length ?? start.childNodes.length) || endOffset > (finish.nodeValue?.length ?? finish.childNodes.length)) return
    const range = document.createRange()
    range.setStart(start, offset)
    range.setEnd(finish, endOffset)
    if (range.toString() !== text) return
    const selection = window.getSelection()
    selection?.removeAllRanges()
    selection?.addRange(range)
    return !!selection
  }
}

// A history entry may render a loading state before the source mounts.
// Stop at the first match, a new user interaction, navigation or timeout.
function restoreWhenReady(restore: ReturnType<typeof returnPoint>) {
  if (restore()) return
  const observer = new MutationObserver(() => {
    if (restore()) stop()
  })
  const timeout = window.setTimeout(stop, 5000)
  function stop() {
    observer.disconnect()
    window.clearTimeout(timeout)
    document.removeEventListener("pointerdown", stop, true)
    document.removeEventListener("keydown", stop, true)
  }
  observer.observe(document.body, { childList: true, subtree: true, characterData: true })
  document.addEventListener("pointerdown", stop, true)
  document.addEventListener("keydown", stop, true)
  return stop
}

export function useSelectedTextActions() {
  const store = useActionContext()
  const navigate = useNavigate()
  const { key } = useLocation()
  const pending = useRef<{ key: string; account: number; route: string; restore: ReturnType<typeof returnPoint> } | null>(null)
  useLayoutEffect(() => {
    if (!store) return
    const point = pending.current
    if (point && point.account !== store.snapshot().account) pending.current = null
    let stopRestore: (() => void) | undefined
    if (pending.current?.key === key && pending.current.route === store.snapshot().route) {
      const restore = pending.current.restore
      pending.current = null
      stopRestore = restoreWhenReady(restore)
    }
    let release: (() => void) | undefined
    let watcher: MutationObserver | undefined
    // A modal can collapse a document selection as it takes focus. Retain the
    // original range until dismissal, including cancellation by backdrop or Esc.
    function onFocus(event: FocusEvent) {
      if (!store || !(event.target instanceof Element)) return
      const dialog = event.target.closest('[role="dialog"],dialog')
      const source = selected(store.snapshot())
      if (!dialog || !source || watcher) return
      watcher = new MutationObserver(() => {
        if (dialog.isConnected) return
        watcher?.disconnect()
        watcher = undefined
        if (source.valid() && !document.activeElement?.closest('[role="dialog"],dialog')) source.restore()
      })
      watcher.observe(document.body, { childList: true, subtree: true })
    }
    function read() {
      if (!store || watcher || document.activeElement?.closest('[role="dialog"],dialog,[role="combobox"]')) return
      const { account, route } = store.snapshot()
      if (!account) return
      const source = capture()
      const previous = selected(store.snapshot())
      if (
        previous &&
        source &&
        previous.text === source.text &&
        previous.anchor === source.anchor &&
        previous.offset === source.offset &&
        previous.end === source.end &&
        previous.endOffset === source.endOffset
      )
        return
      release?.()
      release = undefined
      if (!source?.text.trim()) return
      const revision = crypto.randomUUID()
      captures.set(revision, {
        ...source,
        navigate,
        account,
        route,
        remember() {
          pending.current = { key, account, route, restore: returnPoint(source) }
        }
      })
      const dispose = store.publish({ selection: [{ type: "selectedText", id: revision, revision }] })
      release = () => {
        captures.delete(revision)
        dispose()
      }
    }
    document.addEventListener("focusin", onFocus)
    document.addEventListener("selectionchange", read)
    document.addEventListener("select", read, true)
    return () => {
      stopRestore?.()
      watcher?.disconnect()
      document.removeEventListener("focusin", onFocus)
      document.removeEventListener("selectionchange", read)
      document.removeEventListener("select", read, true)
      release?.()
    }
  }, [store, navigate, key])
}

function selected(context: Context) {
  const [target] = context.selection
  if (context.selection.length !== 1 || target.type !== "selectedText" || target.id !== target.revision) return
  const source = captures.get(target.revision)
  if (source?.account === context.account && source.route === context.route && source.valid()) return source
}

export function selectionCommand(
  id: number,
  key: string,
  label: string,
  run: Destination,
  flow: "direct" | "form" = "form",
  available?: (text: string) => true | string
): Command {
  return {
    key,
    inventory: [id],
    label,
    group: actionLabel("selection"),
    aliases: [],
    icon: ActionIcon,
    target: "selection",
    flow,
    eligible: (context) => {
      const source = selected(context)
      return source ? (available?.(source.text) ?? true) : false
    },
    prepare: adapter(
      () => null,
      async (request) => {
        const source = selected(request.context)
        if (!source) return { status: "cancelled" }
        const go: NavigateFunction = (to: number | To, options?: NavigateOptions) => {
          source.remember()
          return typeof to === "number" ? source.navigate(to) : source.navigate(to, options)
        }
        const result = await run(source.text, go, request)
        if (source.valid() && result.status !== "handoff") source.restore()
        return result
      }
    )
  }
}

export function openJob(text: string, navigate: NavigateFunction, request: Invocation): Result {
  navigate(withRoutePrefix("/jobs/new", routePrefix(request.context.route)), { state: { actionPrompt: text } })
  return { status: "handoff" }
}
