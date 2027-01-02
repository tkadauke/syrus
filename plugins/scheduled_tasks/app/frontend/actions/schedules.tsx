import i18n from "@app/i18n"
import { postJson } from "@app/api/client"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { actionAdapter, type ActionCommand, type ActionContext, type ActionProvider } from "@app/pluginSdk"

function Clock({ className }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <circle cx="12" cy="12" r="9" />
      <path d="M12 6v6l4 2" />
    </svg>
  )
}

const endpoint = "/api/v1/app/scheduled_tasks/actions"

function commands(context: ActionContext): ActionCommand[] {
  const t = (key: string) => i18n.t("scheduled_tasks:actions." + key)
  const repository = context.route.match(/^(?:\/app-shell)?\/repositories\/(\d+)\/scheduled_tasks(?:\/new)?$/)?.[1]
  const base = (id: number, key: string) => ({
    key,
    inventory: [id],
    group: t("group"),
    label: t(key),
    aliases: [],
    icon: Clock,
    eligible: () => true
  })
  function open(path: string) {
    window.location.assign(withRoutePrefix(path, routePrefix(context.route)))
    return { status: "handoff" } as const
  }
  function create(id: number, key: string, path: string): ActionCommand {
    return {
      ...base(id, key),
      target: "global",
      flow: "form",
      prepare: actionAdapter(
        () => null,
        async () => open(path)
      )
    }
  }
  function record(id: number, key: string, type: "scheduled_task" | "cron_template", form?: "edit" | "preview" | "duplicate"): ActionCommand {
    const selected = context.selection.some((item) => item.type === type)
    const target = selected ? "selection" : context.focus?.type === type ? "focus" : context.current?.type === type ? "current" : "explicit"
    const root = type === "scheduled_task" ? "/scheduled_tasks" : "/cron_templates"
    return {
      ...base(id, key),
      target,
      eligible: () => !selected || context.selection.length === 1,
      flow: form ? "form" : "confirmation",
      prepare: actionAdapter(
        () => null,
        async ({ targets, signal }) => {
          const [target] = targets
          if (targets.length !== 1 || target.type !== type || !/^\d+$/.test(target.id)) return { status: "cancelled" }
          const query = new URLSearchParams({ revision: target.revision, account: String(context.account) })
          if (form === "preview") return open(root + "/" + target.id + "?preview=1&" + query)
          const result = await postJson<{ repository_id?: number; completed?: boolean }>(endpoint, { account: context.account, command: key, target }, signal)
          if (signal.aborted) return { status: "cancelled" }
          if (form === "edit") return open(root + "/" + target.id + "/edit?" + query)
          if (form === "duplicate" && result.repository_id)
            return open("/repositories/" + result.repository_id + "/scheduled_tasks/new?duplicate=" + target.id + "&" + query)
          if (!result.completed) return { status: "cancelled", message: t("skipped"), invalidate: ["scheduled_tasks", "calendar"] }
          return { status: "completed", invalidate: ["scheduled_tasks", "cron_templates", "repositories", "calendar"], message: t("done") }
        }
      )
    }
  }
  const inCalendar = context.current?.type === "calendar_day"
  const date = inCalendar && context.focus ? new Date(context.focus.revision) : new Date()
  const localDate = [date.getFullYear(), String(date.getMonth() + 1).padStart(2, "0"), String(date.getDate()).padStart(2, "0")].join("-")
  const day = inCalendar && !context.focus ? context.current?.id : localDate
  return [
    create(355, "new", (repository ? "/repositories/" + repository : "") + "/scheduled_tasks/new"),
    record(356, "edit", "scheduled_task", "edit"),
    record(357, "preview", "scheduled_task", "preview"),
    record(358, "pause", "scheduled_task"),
    record(359, "resume", "scheduled_task"),
    record(360, "run", "scheduled_task"),
    record(361, "delete", "scheduled_task"),
    record(362, "duplicate", "scheduled_task", "duplicate"),
    create(363, "newTemplate", "/cron_templates/new"),
    record(364, "editTemplate", "cron_template", "edit"),
    record(365, "previewTemplate", "cron_template", "preview"),
    record(366, "deleteTemplate", "cron_template"),
    {
      ...create(553, "followUp", "/scheduled_tasks/new?account=" + context.account + "&follow_up=" + encodeURIComponent(day ?? "")),
      group: t("calendar"),
      target: !inCalendar ? "global" : context.focus ? "focus" : "current",
      eligible: (scope) =>
        scope.plugins.includes("calendar") &&
        !scope.selection.some((item) => item.type === "calendar_event") &&
        (!inCalendar || !scope.focus || scope.focus.type === "calendar_event") &&
        /^\d{4}-\d\d-\d\d$/.test(day ?? "")
    }
  ]
}

export default { source: "server", commands } satisfies ActionProvider
