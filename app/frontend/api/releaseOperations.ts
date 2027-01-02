import { postJson } from "./client"
import type { Target } from "../actions/types"

export const operations = "/api/v1/app/admin/release_operations/"
export const runtimeOperations = {
  publishWorker: "publish_worker",
  activate: "activate",
  advance: "advance",
  drain: "drain",
  clearRollout: "clear_rollout",
  forceTerminate: "force_terminate",
  promote: "promote",
  rollback: "rollback",
  revoke: "revoke",
  support: "support"
} as const
export type RuntimeOperation = keyof typeof runtimeOperations
export type Review = { label: string | null; name: string | null; desired: string | null }

export function reviewRelease(command: string, account: number, target?: Target, signal?: AbortSignal) {
  return postJson<Review>(operations + "review", { command, account, target }, signal)
}
