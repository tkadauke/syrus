import { createContext } from "react"
import { postJson } from "@app/api/client"
import type { ActionTarget } from "@app/pluginSdk"

export type CheckAction = { account: number; key: string; target?: ActionTarget; template_revision?: string }
export type Preview = { parent: ActionTarget; label: string; monitor_id: number; target_id: number; template_id?: number; child?: string; run_id?: number }
export const CheckScope = createContext<CheckAction | undefined>(undefined)
export const base = "/api/v1/app/monitors"
export const preview = (action: CheckAction, signal?: AbortSignal) => postJson<Preview>(base + "/action_preview", action, signal)

export function reviewPath(action: CheckAction) {
  const { account, key, target } = action
  return "/monitors?" + new URLSearchParams({ command: key, account: String(account), ...target })
}

export function reviewRequest(params: URLSearchParams): CheckAction {
  const get = (key: string) => params.get(key) ?? ""
  return { account: Number(get("account")), key: get("command"), target: { type: get("type"), id: get("id"), revision: get("revision") } }
}
