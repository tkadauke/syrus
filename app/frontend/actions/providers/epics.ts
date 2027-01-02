import { ApiError, postJson } from "../../api/client"
import { ColumnsIcon } from "../../components/ColumnsIcon"
import i18n from "../../i18n"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { routePrefix } from "../../lib/routing"
import { adapter, type Command, type Flow, type Invocation, type Provider, type Result } from "../types"
import type { Preview } from "../../routes/EpicActionReview"

const inventory = [
  [218, "new", "form"],
  [219, "edit", "form"],
  [220, "archive", "confirmation"],
  [221, "claim", "direct"],
  [222, "unclaim", "confirmation"],
  [223, "reassign", "form"],
  [224, "start", "confirmation"],
  [225, "state", "form-confirmation"],
  [226, "job", "form"],
  [227, "add_dependency", "form"],
  [228, "remove_dependency", "form-confirmation"],
  [229, "approval", "protected"],
  [230, "plan", "direct"],
  [231, "unland", "protected"],
  [232, "identifier", "direct"],
  [233, "link", "direct"],
  [234, "history", "picker"],
  [235, "bulk_start", "confirmation"],
  [547, "backlog", "confirmation"],
  [548, "restack", "protected"]
] as const satisfies readonly (readonly [number, string, Flow])[]

type Key = (typeof inventory)[number][1]

async function run(command: Key, request: Invocation): Promise<Result> {
  try {
    return await perform(command, request)
  } catch (error) {
    if (request.signal.aborted) return { status: "cancelled" }
    if (!(error instanceof ApiError)) {
      reportHandledError(error, { surface: "epics", operation: command, stage: "action", recoverability: "unknown" })
    }
    return {
      status: "cancelled",
      message: error instanceof ApiError ? error.message : i18n.t("epics:command_error"),
      invalidate: ["epics", "dashboard", "jobs"]
    }
  }
}

async function perform(command: Key, { context, targets, signal }: Invocation): Promise<Result> {
  const body = { command, targets, account: context.account }
  const execute = async (fields = {}): Promise<Result> => {
    signal.throwIfAborted()
    const { message } = await postJson<{ message: string }>("/api/v1/app/epics/actions/execute", { ...body, ...fields }, signal)
    return { status: "completed", message, invalidate: ["epics", "dashboard", "jobs"] }
  }
  if (["archive", "claim", "unclaim", "start", "bulk_start", "backlog"].includes(command)) return execute()

  const data = await postJson<Preview>("/api/v1/app/epics/actions/preview", body, signal)
  signal.throwIfAborted()
  const destinations = {
    new: "/epics/new",
    edit: `/epics/${targets[0]?.id}/edit`,
    job: `/jobs/new?repository_id=${data.repository_id}&epic_id=${targets[0]?.id}`
  }
  if (command === "new" || command === "edit" || command === "job") {
    window.location.assign(routePrefix(context.route) + destinations[command])
    return { status: "handoff" }
  }
  if (command === "identifier" || command === "link") {
    await navigator.clipboard.writeText(command === "identifier" ? data.slug : new URL(data.path, window.location.origin).href)
    return { status: "completed", message: i18n.t("epics:actions.copied") }
  }

  const { reviewEpic } = await import("../../routes/EpicActionReview")
  const fields = await reviewEpic(command, data, Number(targets[0].id), signal)
  if (!fields) return { status: "cancelled" }
  if (command === "history" || command === "plan") return { status: "completed" }
  return execute(fields)
}

export default {
  source: "server",
  commands(context) {
    return inventory.map(([id, key, flow]): Command => {
      const bulk = key === "bulk_start"
      const presentation = {
        key,
        inventory: [id],
        icon: ColumnsIcon,
        aliases: [],
        label: i18n.t(`epics:actions.${key}`),
        group: i18n.t(bulk ? "epics:title" : "epics:detail_label"),
        target: key === "new" ? "global" : bulk ? "selection" : context.current?.type === "epic" ? "current" : "explicit",
        eligible: () => !bulk || (context.selection.length > 0 && context.selection.every((item) => item.type === "epic"))
      } satisfies Pick<Command, "key" | "inventory" | "icon" | "aliases" | "label" | "group" | "target" | "eligible">
      if (flow === "protected") {
        return {
          ...presentation,
          flow,
          async handoff(request) {
            const result = await run(key, request)
            return { ...result, status: result.status === "cancelled" ? "cancelled" : "handoff" }
          }
        }
      }
      return {
        ...presentation,
        flow,
        prepare: adapter(
          () => null,
          (request) => run(key, request)
        )
      }
    })
  }
} satisfies Provider
