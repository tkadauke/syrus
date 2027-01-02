import { useLayoutEffect, useRef } from "react"
import { useActionContext } from "./ActionScope"
import type { Context, Invocation, Result, Target } from "./types"
import { adapter, type Command } from "./types"
import i18n from "../i18n"

export type Effect = (request: Invocation) => void | Result | Promise<void | Result>
export type Binding = { run: Effect; insert?(text: string): void; disabled?: string }
export type Bindings = Record<string, Binding | undefined>
type Owner = { account: number; route: string; type: string; id: string; bindings: Bindings }
const owners = new Map<string, Owner>()

// Only opaque revisions enter ActionContext. Drafts, DOM ranges and owner callbacks
// stay local, and are retired together when the owning view changes.
const focused = new WeakMap<object, () => void>()
export function clearChatFocus(store: object) {
  focused.get(store)?.()
  focused.delete(store)
}

export function useChatTarget(field: "focus" | "current", type: string, id: string, version: string, bindings: Bindings) {
  const store = useActionContext()
  const activate = useRef<() => void>(() => {})
  const latest = useRef(bindings)
  useLayoutEffect(() => {
    latest.current = bindings
  })
  useLayoutEffect(() => {
    if (!store || !id) return
    const revision = crypto.randomUUID()
    const { route } = store.snapshot()
    owners.set(revision, {
      get account() {
        return store.snapshot().account
      },
      route,
      type,
      id,
      get bindings() {
        return latest.current
      }
    })
    let dispose: (() => void) | undefined
    function publish() {
      if (!store) return
      if (field === "focus") {
        if (store.snapshot().focus?.revision === revision) return
        clearChatFocus(store)
      }
      dispose = store.publish({ [field]: { type, id, revision } })
      if (field === "focus") focused.set(store, dispose)
    }
    activate.current = publish
    if (field === "current") publish()
    return () => {
      owners.delete(revision)
      if (focused.get(store) === dispose) focused.delete(store)
      dispose?.()
      activate.current = () => {}
    }
  }, [store, field, type, id, version])
  return { tabIndex: 0, onFocusCapture: () => activate.current(), onPointerDownCapture: () => activate.current() }
}

export function binding(context: Context, target: Target | undefined, key: string) {
  const owner = target && owners.get(target.revision)
  return owner && owner.id === target?.id && owner.type === target.type && owner.account === context.account && owner.route === context.route
    ? owner.bindings[key]
    : undefined
}

export function ActionIcon({ className }: { className?: string }) {
  return (
    <svg className={className} fill="none" stroke="currentColor" strokeWidth="1.6" viewBox="0 0 24 24" aria-hidden="true">
      <path d="M4 4h16v13H9l-5 4zM8 9h8m-8 4h5" />
    </svg>
  )
}

export function actionLabel(key: string) {
  return i18n.t("chat:actions." + key)
}

export function ownerCommand(
  id: number,
  group: string,
  key: string,
  target: "focus" | "current" | "explicit",
  flow: Exclude<Command["flow"], "protected">
): Command {
  function resolve(context: Context) {
    if (key === "quote") {
      const composer = binding(context, context.current, "insertQuote")
      if (!composer?.insert) return
      const quote = binding(context, context.focus, key)
      return quote && { ...quote, disabled: composer.disabled }
    }
    return binding(context, target === "focus" ? context.focus : context.current, key)
  }
  return {
    inventory: [id],
    key,
    label: actionLabel(key),
    group: actionLabel(group),
    aliases: [],
    icon: ActionIcon,
    target,
    flow,
    eligible(context) {
      const action = resolve(context)
      return action?.disabled || !!action
    },
    prepare: adapter(
      () => null,
      async (request) => {
        const action = resolve(request.context)
        if (!action || action.disabled) return { status: "cancelled" }
        return (await action.run(request)) ?? { status: flow === "direct" || flow === "confirmation" ? "completed" : "handoff" }
      }
    )
  }
}
