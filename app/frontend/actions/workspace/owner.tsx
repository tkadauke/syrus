import { reportHandledError } from "../../lib/handledErrorReporting"
import { ApiError } from "../../api/client"
import { useLayoutEffect, useRef } from "react"
import { GoToIcon, type GoToIconName } from "../../components/goto/icons"
import i18n from "../../i18n"
import { useActionContext } from "../ActionScope"
import { adapter, type Command, type Context, type Invocation, type Result } from "../types"

// The SDK hands providers cloned snapshots. Bind callbacks to the live
// signed-in shell, never put functions or record data into published IDs.
export function owner<T>() {
  const mounted = new Set<{ matches(context: Context): boolean; read(): T }>()
  function useOwner(value: T, revision = "") {
    const store = useActionContext()
    const latest = useRef(value)
    useLayoutEffect(() => {
      latest.current = value
    })
    useLayoutEffect(() => {
      if (!store) return
      const entry = {
        read: () => latest.current,
        matches(context: Context) {
          const scope = store.snapshot()
          return (
            scope.account > 0 &&
            scope.account === context.account &&
            scope.route === context.route &&
            scope.accessVersion === context.accessVersion &&
            JSON.stringify(scope.plugins) === JSON.stringify(context.plugins)
          )
        }
      }
      mounted.add(entry)
      const retire = store.publish({})
      return () => {
        mounted.delete(entry)
        retire()
      }
    }, [store, revision])
  }
  function get(context: Context) {
    const matches = [...mounted].filter((entry) => entry.matches(context))
    return matches.length === 1 ? matches[0].read() : undefined
  }
  return { useOwner, get, mounted: () => mounted.size > 0 }
}

export const label = (key: string) => i18n.t("nav:workspace_actions." + key)
export const handoff = { status: "handoff" } as const
export const completed = { status: "completed" } as const
export const cancelled = () => ({ status: "cancelled", message: label("unavailable") }) as const

export function command(
  id: number,
  key: string,
  group: string,
  icon: GoToIconName,
  flow: Exclude<Command["flow"], "protected">,
  run: (invocation: Invocation) => Result | Promise<Result>,
  options: Partial<Pick<Command, "eligible" | "target" | "label" | "aliases">> = {}
): Command {
  return {
    key,
    inventory: [id],
    group: label(group),
    label: label(key),
    aliases: [],
    target: "global",
    flow,
    icon: ({ className }) => <GoToIcon name={icon} className={className} />,
    eligible: () => true,
    prepare: adapter(
      () => null,
      async (request) => {
        try {
          return await run(request)
        } catch (error) {
          if (!request.signal.aborted && !(error instanceof ApiError))
            reportHandledError(error, { surface: "actions", operation: "workspace", stage: "execute", recoverability: "retryable" })
          return cancelled()
        }
      }
    ),
    ...options
  }
}
