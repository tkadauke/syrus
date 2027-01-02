import type { Flow, Invocation, Result } from "../../../actions/types"
import { deleteJson, patchJson, postForm, postJson } from "../../../api/client"
import i18n from "../../../i18n"
import { errorMessage } from "../../../lib/errorMessage"
import { reportHandledError } from "../../../lib/handledErrorReporting"

export type Option = [string | number, string]
export type Options = {
  slug: string
  title: string
  choices?: Option[]
  removals?: Option[]
  current?: string | number
  summary?: string
  run?: number
}
type Response = { message?: string; redirect_to?: string; rollback_job_path?: string }
type Values = { value: string; remove: string; files: File[]; review?: string }
export type Workflow = ReturnType<typeof workflow>
export type JobKey = keyof Workflow["writes"] | "identifier" | "link" | "answer" | "plan" | "stuck"

function workflow(request: Invocation, key: string) {
  const { targets, context, signal } = request
  const [target] = targets
  if (targets.length !== 1 || target.type !== "job" || !/^\d+$/.test(target.id)) throw new TypeError()
  const base = "/api/v1/app/jobs/" + target.id
  const guard =
    "?" +
    new URLSearchParams({
      job_action: key,
      action_account: String(context.account),
      action_job: target.id,
      action_revision: target.revision
    })
  const params = { target, command: key, account: context.account }
  const options = (query = "", cancel = signal) => postJson<Options>(base + "/collaboration/options", { ...params, query }, cancel)
  const post = (path: string, body = {}) => postJson<Response>(base + path + guard, body, signal)
  const patch = (path: string, body: object) => patchJson<Response>(base + path + guard, body)
  const destroy = (path: string) => deleteJson<Response>(base + path + guard)
  const planning = ({ value, remove }: Values) => postJson<Response>(base + "/collaboration/planning", { ...params, value, remove }, signal)
  const discussion = ({ value }: Values) => post("/start_chat", { message: value })
  const writes = {
    pin: () => post("/pin"),
    unpin: () => destroy("/pin"),
    claim: () => post("/claim"),
    release: () => destroy("/claim"),
    valid: () => post("/mark_valid"),
    discussion,
    failure: discussion,
    feedback: ({ value }: Values) => post("/chat_feedback", { body: value, expected_revision: target.revision }),
    priority: ({ value }: Values) => patch("/priority", { priority: value }),
    provider: ({ value }: Values) => patch("/provider_setting", { job_provider_setting: value }),
    owner: ({ value }: Values) => patch("/owner", { owner_user_id: value }),
    stack: ({ value }: Values) => patch("/stack_base", { stack_base: value }),
    addTag: ({ value }: Values) => post("/tags", { tag_name: value }),
    removeTag: ({ value }: Values) => destroy("/tags/" + encodeURIComponent(value)),
    removeDependency: ({ value }: Values) => destroy("/dependencies/" + encodeURIComponent(value)),
    removeEpicDependency: ({ value }: Values) => destroy("/epic_dependencies/" + encodeURIComponent(value)),
    attach: ({ files }: Values) => {
      const form = new FormData()
      files.forEach((file) => form.append("job_attachment[files][]", file))
      return postForm<Response>(base + "/attachments" + guard, form)
    },
    detach: ({ value }: Values) => destroy("/attachments/" + encodeURIComponent(value)),
    assignEpic: planning,
    removeEpic: planning,
    addDependency: planning,
    addEpicDependency: planning,
    replace: planning,
    track: planning,
    move: ({ review }: Values) => post("/ref_movement_actions", { action_name: "send_job_upstream", review }),
    unland: ({ review }: Values) => post("/unland", { review })
  }
  async function save(values: Values): Promise<Result> {
    signal.throwIfAborted()
    if (!Object.hasOwn(writes, key)) throw new TypeError()
    const response = await writes[key as keyof typeof writes](values)
    signal.throwIfAborted()
    const path = response.redirect_to || response.rollback_job_path
    if (path && /^\/(chats|jobs)\/\d+$/.test(path)) window.location.assign(path)
    return {
      status: path ? "handoff" : "completed",
      message: response.message || i18n.t("jobs:collaboration.done"),
      invalidate: ["jobs", "epics", "dashboard"]
    }
  }
  return { target, signal, options, guard, base, writes, save }
}

export async function perform(request: Invocation, key: JobKey, flow: Flow): Promise<Result> {
  try {
    return await run(request, key, flow)
  } catch (error) {
    if (request.signal.aborted) return { status: "cancelled" }
    reportHandledError(error, { surface: "actions", operation: "jobCollaboration", stage: "execute", recoverability: "retryable" })
    return { status: "cancelled", message: errorMessage(error, i18n.t("jobs:command_error")), invalidate: ["jobs"] }
  }
}

async function run(request: Invocation, key: JobKey, flow: Flow): Promise<Result> {
  const work = workflow(request, key)
  const options = await work.options()
  work.signal.throwIfAborted()
  if (key === "identifier" || key === "link") {
    await navigator.clipboard.writeText(key === "identifier" ? options.slug : new URL("/jobs/" + work.target.id, window.location.origin).href)
    return { status: "completed", message: i18n.t("jobs:collaboration.done") }
  }
  if (key === "pin" || key === "unpin" || key === "claim") return work.save({ value: "", remove: "", files: [] })
  const { openJobAction } = await import("./JobActionDialog")
  work.signal.throwIfAborted()
  return openJobAction({ work, command: key, flow, options })
}
