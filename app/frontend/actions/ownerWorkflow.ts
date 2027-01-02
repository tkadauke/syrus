import { ApiError, postJson } from "../api/client"
import { routePrefix, withRoutePrefix } from "../lib/routing"
import type { Invocation as ActionInvocation } from "./types"

export function ownerWorkflow(provider: string) {
  async function available({ context, targets, signal }: ActionInvocation, key: string) {
    const { account, route } = context
    try {
      const response = await postJson<{ rows: { key: string; disabled: string | null }[]; failed: boolean }>(
        "/api/v1/app/actions/discover",
        { account, route, provider, current: targets[0], selection: [] },
        signal
      )
      return !signal.aborted && !response.failed && response.rows.some((row) => row.key === key && !row.disabled)
    } catch (error) {
      if (signal.aborted || (error instanceof ApiError && [403, 404, 409].includes(error.status))) return false
      throw error
    }
  }

  function open(request: ActionInvocation, path: string) {
    window.location.assign(withRoutePrefix(path, routePrefix(request.context.route)))
    return { status: "handoff" } as const
  }

  return { available, open }
}
