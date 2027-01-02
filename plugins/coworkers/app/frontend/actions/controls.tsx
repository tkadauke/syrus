import { reportHandledError } from "@app/lib/handledErrorReporting"
import { ApiError, deleteJson, patchJson, postJson } from "@app/api/client"
import i18n from "@app/i18n"
import { routePrefix } from "@app/lib/routing"
import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult } from "@app/pluginSdk"
import {
  TeamIcon,
  PlusIcon,
  PencilIcon,
  ScheduleIcon,
  LockIcon,
  ServerIcon,
  RepositoryIcon,
  HideIcon,
  UserIcon,
  ActivityIcon
} from "@app/routes/appChromeV2/icons"

const root = "/api/v1/app/coworkers"
const t = (key: string) => i18n.t("coworkers:actions." + key)

type Operation = (request: ActionInvocation, path: string, child: string, proof: URLSearchParams) => Promise<ActionResult>
type Definition = [number, string, ActionCommand["flow"], Operation, "global" | "profile" | "explicit"]

function proofFor(request: ActionInvocation, key: string) {
  const target = request.targets[0]
  const proof = new URLSearchParams({ command: key, action_account: String(request.context.account) })
  if (target) {
    proof.set("action_type", target.type)
    proof.set("action_target", target.id)
    proof.set("action_revision", target.revision)
  }
  return proof
}

function screen(tab: string): Operation {
  return async ({ context, signal }, path, _child, proof) => {
    await postJson(root + "/action_check", Object.fromEntries(proof), signal)
    if (signal.aborted) return { status: "cancelled" }
    if (tab) proof.set("tab", tab)
    window.location.assign(routePrefix(context.route) + path + "?" + proof)
    return { status: "handoff" }
  }
}

type Response = { chat_path?: string; fired?: boolean; message?: string }
function write(url: (id: string, child: string) => string, method = "POST"): Operation {
  return async ({ context, signal, targets }, _path, child, proof) => {
    const id = targets[0].id.split(":")[0]
    const endpoint = "/api/v1/app/" + url(id, child) + "?" + proof
    const response = await (method === "DELETE"
      ? deleteJson<Response>(endpoint)
      : method === "PATCH"
        ? patchJson<Response>(endpoint)
        : postJson<Response>(endpoint, undefined, signal))
    if (signal.aborted) return { status: "cancelled" }
    if (response?.chat_path) window.location.assign(routePrefix(context.route) + response.chat_path)
    return {
      status: response?.fired === false ? "cancelled" : "completed",
      message: response?.fired === false ? t("skipped") : response?.message || t("done"),
      invalidate: ["coworkers", "chats", "sidebar_badge"]
    }
  }
}

const agent = (id: string, chat: string) => `chats/${chat}/agents/${id}`
const schedule = (suffix: string) => write((id, task) => `coworkers/${id}/schedules/${task}/${suffix}`)
const icons: Record<string, ActionCommand["icon"]> = {
  create: PlusIcon,
  update: PencilIcon,
  destroy: HideIcon,
  restore: UserIcon,
  update_grant: LockIcon,
  disable_autonomy: LockIcon,
  environment_action: ServerIcon,
  create_chat: PlusIcon,
  retry_workspace_save: RepositoryIcon,
  approve: LockIcon,
  reject: LockIcon,
  create_schedule: ScheduleIcon,
  update_schedule: ScheduleIcon,
  pause_schedule: ScheduleIcon,
  resume_schedule: ScheduleIcon,
  fire_schedule: ScheduleIcon,
  test_remote: RepositoryIcon,
  retry_provisioning_cleanup: ActivityIcon,
  acknowledge_provisioning_cleanup: ActivityIcon
}
const definitions: Definition[] = [
  [367, "create", "form", screen(""), "global"],
  [368, "update", "form", screen(""), "profile"],
  [369, "destroy", "confirmation", write((id) => "coworkers/" + id, "DELETE"), "profile"],
  [370, "restore", "confirmation", write((id) => `coworkers/${id}/restore`), "profile"],
  [371, "update_grant", "protected", screen("capabilities"), "profile"],
  [372, "disable_autonomy", "confirmation", write((id) => `coworkers/${id}/autonomy/disable`), "explicit"],
  [373, "environment_action", "protected", screen("environment"), "profile"],
  [374, "create_chat", "direct", write((id) => `coworkers/${id}/chats`), "profile"],
  [375, "add_to_chat", "picker", write(agent), "explicit"],
  [376, "remove_from_chat", "form-confirmation", write(agent, "DELETE"), "explicit"],
  [377, "update_chat_agent", "picker", write(agent, "PATCH"), "explicit"],
  [
    378,
    "retry_workspace_save",
    "confirmation",
    async (request, path, child, proof) => {
      proof.set("chat_id", child)
      return write((id) => `coworkers/${id}/workspace/retry`)(request, path, child, proof)
    },
    "explicit"
  ],
  [379, "approve", "protected", screen("approvals"), "explicit"],
  [380, "reject", "confirmation", write((id, approval) => `coworkers/${id}/approvals/${approval}/reject`), "explicit"],
  [381, "create_schedule", "form", screen("schedule"), "profile"],
  [382, "update_schedule", "form", screen("schedule"), "explicit"],
  [383, "pause_schedule", "confirmation", schedule("pause"), "explicit"],
  [384, "resume_schedule", "confirmation", schedule("resume"), "explicit"],
  [385, "fire_schedule", "confirmation", schedule("fire_now"), "explicit"],
  [386, "test_remote", "direct", write(() => "coworkers/test_remote"), "profile"],
  [387, "retry_provisioning_cleanup", "protected", screen(""), "explicit"],
  [388, "acknowledge_provisioning_cleanup", "protected", screen(""), "explicit"]
]

export default {
  source: "server",
  commands(context): ActionCommand[] {
    return definitions.map(([number, key, flow, operation, scope]) => {
      const base = {
        key,
        inventory: [number],
        group: t("group"),
        label: t(key),
        aliases: [],
        icon: icons[key] ?? TeamIcon,
        target: scope === "profile" ? (context.current ? ("current" as const) : ("explicit" as const)) : scope,
        eligible: () => /^\/(?:app-shell\/)?coworkers(?:\/[1-9]\d*)?\/?$/.test(context.route)
      }
      const run = async (request: ActionInvocation): Promise<ActionResult> => {
        const [id, child] = request.targets[0]?.id.split(":") || []
        const path =
          key === "create"
            ? "/coworkers/new"
            : request.targets[0]?.type === "coworkers.cleanup"
              ? "/coworkers"
              : "/coworkers/" + id + (key === "update" ? "/edit" : "")
        try {
          return await operation(request, path, child, proofFor(request, key))
        } catch (error) {
          reportHandledError(error, { surface: "coworkers", operation: key, stage: "execute", recoverability: "retryable" })
          return { status: "cancelled", message: error instanceof ApiError ? error.message : i18n.t("coworkers:error"), invalidate: ["coworkers"] }
        }
      }
      if (flow === "protected")
        return {
          ...base,
          flow,
          handoff: async (request) => {
            const result = await run(request)
            return { ...result, status: result.status === "handoff" ? "handoff" : "cancelled" }
          }
        }
      return { ...base, flow, prepare: actionAdapter(() => null, run) }
    })
  }
} satisfies ActionProvider
