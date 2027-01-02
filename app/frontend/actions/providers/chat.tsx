import { PinIcon } from "../../components/PinIcon"
import { StopIcon } from "../../components/StopIcon"
import { GearIcon } from "../../components/GearIcon"
import { postJson } from "../../api/client"
import i18n from "../../i18n"
import { routePrefix, withRoutePrefix } from "../../lib/routing"
import { chatWorkspace } from "../../routes/chat/actionContext"
import { collectChatInput } from "../../routes/chat/ActionForm"
import { adapter, type Command, type Flow, type Invocation, type Provider, type Result } from "../types"

const inventory = [
  [33, "new_chat", "direct"],
  [34, "new_in_repository", "picker"],
  [35, "rename", "form"],
  [36, "branch", "form"],
  [37, "copy_link", "direct"],
  [38, "find", "form"],
  [39, "bookmarks", "direct"],
  [40, "pins", "direct"],
  [41, "attach", "picker"],
  [42, "detach", "form-confirmation"],
  [43, "switch_provider", "picker"],
  [44, "share", "form-confirmation"],
  [45, "participants", "picker"],
  [46, "remove", "form-confirmation"],
  [47, "revoke", "form-confirmation"],
  [48, "hide", "direct"],
  [49, "unhide", "direct"],
  [50, "mark_read", "direct"],
  [51, "mark_unread", "direct"],
  [52, "clear_messages", "confirmation"],
  [53, "destroy", "confirmation"],
  [54, "stop", "confirmation"],
  [55, "retry_turn", "confirmation"],
  [56, "edit_goal", "form"],
  [57, "stop_goal", "confirmation"],
  [58, "proposal", "form"],
  [61, "create_coding_handoff", "form-confirmation"],
  [62, "cancel_coding_checkout", "confirmation"],
  [528, "pin", "direct"],
  [529, "unpin", "direct"],
  [530, "schedule", "form"],
  [531, "cancel_wakeup", "form-confirmation"],
  [533, "submit", "protected"],
  [534, "start_loop", "form-confirmation"],
  [535, "pause_loop", "confirmation"],
  [536, "resume_loop", "confirmation"],
  [537, "stop_loop", "confirmation"],
  [538, "fork", "form"],
  [539, "summarize", "form"]
] as const satisfies readonly [number, string, Flow][]

type Key = (typeof inventory)[number][1]
const explicit: Key[] = ["rename", "branch", "copy_link", "hide", "unhide", "mark_read", "mark_unread", "pin", "unpin"]
const completed = { status: "completed" } as const
const cancelled = { status: "cancelled" } as const

function ChatIcon({ className }: { className?: string }) {
  return (
    <svg viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden>
      <path d="M5 4h14a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-9l-6 4v-4a2 2 0 0 1-1-2V6a2 2 0 0 1 2-2Z" />
    </svg>
  )
}

function actionIcon(path: string) {
  return function ActionIcon({ className }: { className?: string }) {
    return (
      <svg viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
        <path d={path} />
      </svg>
    )
  }
}

const branchIcon = actionIcon("M6 3v18M6 16c0-8 12-2 12-12m-4 4 4-4 4 4")
const icons: Partial<Record<Key, Command["icon"]>> = {
  new_chat: actionIcon("M5 12h14M12 5v14"),
  new_in_repository: actionIcon("M2 6h8l2 2h10v12H2zM12 11v6m-3-3h6"),
  rename: actionIcon("M4 16 16 4l4 4L8 20H4zM13 7l4 4"),
  branch: branchIcon,
  fork: branchIcon,
  copy_link: actionIcon("M9 9h11v12H9zM5 15H3V3h11v2"),
  find: actionIcon("M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0Zm-2 5 6 6"),
  bookmarks: actionIcon("M5 3h14v18l-7-5-7 5z"),
  share: actionIcon("M12 15V3m-5 5 5-5 5 5M4 13v8h16v-8"),
  destroy: actionIcon("M3 6h18M9 6V3h6v3M6 6l1 15h10l1-15M10 10v7m4-7v7"),
  schedule: actionIcon("M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0ZM12 7v5l4 2"),
  pin: PinIcon,
  unpin: PinIcon,
  pins: PinIcon,
  stop: StopIcon,
  stop_goal: StopIcon,
  stop_loop: StopIcon,
  switch_provider: GearIcon,
  participants: GearIcon
}

type Values = Record<string, string | string[]>
const inputFields: Partial<Record<Key, string[]>> = {
  rename: ["name"],
  branch: ["title"],
  attach: ["repository_id"],
  detach: ["repository_id"],
  switch_provider: ["provider"],
  share: ["recipient"],
  participants: ["user_id"],
  remove: ["user_id"],
  revoke: ["id"],
  edit_goal: ["prompt", "completion_condition"],
  proposal: ["title", "description"],
  create_coding_handoff: ["job_id"],
  schedule: ["prompt", "fire_at"],
  cancel_wakeup: ["wakeup_id"],
  start_loop: ["prompt", "interval_seconds"],
  fork: ["title", "message_ids"],
  summarize: ["prompt"],
  submit: ["title", "description"]
}

function parse(key: Key, input: unknown): Values | undefined {
  if (input == null) return
  if (typeof input !== "object" || Array.isArray(input)) throw new TypeError(key)
  const values: Values = {}
  for (const field of inputFields[key] ?? []) {
    const value = (input as Record<string, unknown>)[field]
    if (field === "message_ids" && Array.isArray(value) && value.length && value.length <= 40 && value.every((id) => /^\d+$/.test(String(id))))
      values[field] = value.map(String)
    else if (field === "interval_seconds" || field === "completion_condition") values[field] = String(value ?? "")
    else if (field !== "message_ids" && typeof value === "string" && value.trim()) values[field] = value.trim()
    else throw new TypeError(field)
  }
  return values
}

async function perform(key: Key, flow: Flow, label: string, request: Invocation, input?: Values): Promise<Result> {
  const { context, signal } = request
  const [target] = request.targets
  const workspace = chatWorkspace(context.current)
  const payload = workspace?.payload
  const account = context.account
  const done = (path?: string) => {
    if (!signal.aborted) {
      if (workspace) workspace.refresh(key, path)
      else if (path) window.location.assign(withRoutePrefix(path, routePrefix(context.route)))
    }
    return { ...completed, invalidate: ["chats"] }
  }
  if (key === "new_chat" || key === "new_in_repository") {
    const created = await postJson<{ redirect_to: string }>(
      "/api/v1/app/chat_actions/create",
      {
        account,
        repository_id: target?.id,
        revision: target?.revision,
        client_idempotency_key: crypto.randomUUID()
      },
      signal
    )
    return done(created.redirect_to)
  }
  if (key === "copy_link") {
    await navigator.clipboard.writeText(new URL(`/chats/${target.id}`, window.location.origin).href)
    return completed
  }
  if (key === "bookmarks" || key === "find" || key === "pins") {
    if (!workspace) return cancelled
    if (key === "pins") workspace.open("pinned")
    else workspace[key]()
    return completed
  }
  const needsForm = flow === "form" || flow === "picker" || flow === "form-confirmation" || flow === "protected"
  const fields =
    needsForm && !input ? await collectChatInput({ request, keyName: key, label, review: flow === "form-confirmation" || flow === "protected" }) : input
  if (signal.aborted || (needsForm && !fields)) return cancelled
  const values = parse(key, fields) ?? {}
  if (key === "schedule") values.fire_at = new Date(String(values.fire_at)).toISOString()
  if (key === "share") {
    const [type, id] = JSON.parse(String(values.recipient))
    delete values.recipient
    if (type === "User") values.user_id = String(id)
    else Object.assign(values, { target_type: type, target_id: id })
  }
  if (key === "proposal" || key === "submit")
    Object.assign(values, { repository_id: payload?.chat.repository?.id, branch: payload?.chat.coding_checkout_branch })
  const result = await postJson<{ app_path?: string } | undefined>(
    `/api/v1/app/chats/${target.id}/actions/${key}`,
    {
      ...values,
      account,
      revision: target.revision
    },
    signal
  )
  return done(result?.app_path)
}

export default {
  source: "server",
  commands(context) {
    const current = context.current?.type === "chat"
    return inventory.map(([number, key, flow]): Command => {
      const label = i18n.t(`chat:actions.${key}`)
      const base = {
        key,
        label,
        group: i18n.t("chat:title"),
        inventory: [number],
        aliases: [],
        icon: icons[key] ?? ChatIcon,
        target: key === "new_chat" ? "global" : key === "new_in_repository" || (!current && explicit.includes(key)) ? "explicit" : "current",
        eligible() {
          if (key === "new_chat" || key === "new_in_repository") return true
          if (!current) return explicit.includes(key)
          const workspace = chatWorkspace(context.current)
          if (key === "pins") return !!workspace?.tabs.includes("pinned")
          return !!workspace
        }
      } as const
      if (flow === "protected")
        return {
          ...base,
          flow,
          async handoff(request) {
            const outcome = await perform(key, flow, label, request)
            return outcome.status === "cancelled" ? cancelled : { ...outcome, status: "handoff" as const }
          }
        }
      return {
        ...base,
        flow,
        prepare: adapter(
          (input) => parse(key, input),
          (request, input) => perform(key, flow, label, request, input)
        )
      }
    })
  }
} satisfies Provider
