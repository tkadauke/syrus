import { clearGithubCache, runConsoleCommand } from "../../api/adminConsole"
import { syncAdminGithubAppInstallations } from "../../api/adminGithubApp"
import { refreshInstallations } from "../../api/adminInstallations"
import { createAdminInvitation } from "../../api/adminInvitations"
import { fetchAdminSettings, startPlatformPolling } from "../../api/adminSettings"
import { getJson, postJson } from "../../api/client"
import { fileEventJob } from "../../api/eventActions"
import { discoverMaintenanceTasks, fetchAdminMaintenanceTask } from "../../api/maintenanceTasks"
import i18n from "../../i18n"
import { routePrefix } from "../../lib/routing"
import { ServerIcon, TeamIcon, SetupIcon } from "../../routes/appChromeV2/icons"
import { adminForm, copy } from "../adminForm"
import { adapter, type Choice, type Command, type Context, type Flow, type Invocation, type Provider, type Result } from "../types"

const operations = "/api/v1/app/admin/operations/"
const completed = (message?: string): Result => ({ status: "completed", message, invalidate: ["admin", "maintenance_tasks", "bootstrap", "jobs"] })
const cancelled = { status: "cancelled" } as const
const handoff = { status: "handoff" } as const

async function recheck({ context, targets, signal }: Invocation, key: string) {
  const { account, route, current, selection, focus } = context
  const target = targets[0]
  const body = { provider: "core.administration", account, route, current, selection, focus, command: key, query: target?.id ?? "" }
  const path = "/api/v1/app/actions/"
  if (target) {
    const { rows } = await postJson<{ rows: Choice[] }>(path + "lookup", body, signal)
    const choice = rows.find((row) => row.id === target.id && row.type === target.type && row.revision === target.revision)
    if (!choice) throw new Error(copy("stale"))
    return choice
  }
  const { rows } = await postJson<{ rows: { key: string; disabled?: string }[] }>(path + "discover", body, signal)
  if (!rows.some((row) => row.key === key && !row.disabled)) throw new Error(copy("stale"))
}

function write(request: Invocation, key: string, extra = {}) {
  return postJson(operations + key, { account: request.context.account, target: request.targets[0], ...extra }, request.signal)
}

async function startTask(request: Invocation) {
  const [target] = request.targets
  const task = await fetchAdminMaintenanceTask(target.id, request.signal)
  if (String(task.id) !== target.id || task.action_revision !== target.revision) throw new Error(copy("stale"))
  const review = await adminForm(request.signal, {
    key: "start_task",
    detail: [`#${task.id} · ${task.title}`, task.summary, task.pending_reason, task.current_step_title].filter(Boolean).join("\n"),
    acknowledgement: copy("start_task_review")
  })
  if (!review || request.signal.aborted) return cancelled
  await write(request, "start_task")
  return completed()
}

async function probe({ context, signal }: Invocation) {
  const account = context.account
  const options = await postJson<{ providers: string[]; systems: string[] }>(operations + "probe_options", { account }, signal)
  const provider_probe = await adminForm(signal, {
    key: "probe_provider",
    fields: [
      { name: "provider", options: options.providers },
      { name: "worker_os", options: options.systems }
    ]
  })
  if (!provider_probe) return cancelled
  const { id } = await postJson<{ id: number }>(operations + "probe_provider", { account, provider_probe }, signal)
  return completed(i18n.t("admin:operations.queued", { id }))
}

async function diagnose({ signal }: Invocation) {
  const input = await adminForm(signal, { key: "diagnose_installation", fields: [{ name: "repository" }] })
  if (!input) return cancelled
  const data = await getJson<{ repositories: unknown[]; recommended_next_action: string }>(
    "/api/v1/app/admin/installations/diagnostic?repository=" + encodeURIComponent(input.repository),
    { signal }
  )
  return completed(data.repositories.length ? input.repository + " · " + copy("diagnostics." + data.recommended_next_action) : copy("no_matches"))
}

async function report(request: Invocation) {
  const repository = (await fetchAdminSettings()).settings.report_issue_repo_slug
  const body = await adminForm(request.signal, {
    key: "report_issue",
    detail: "GitHub · " + repository,
    fields: [{ name: "title" }, { name: "body", type: "textarea", optional: true }]
  })
  if (!body) return cancelled
  await recheck(request, "report_issue")
  const result = await postJson<{ issue_url: string }>(
    "/api/v1/app/report_issue",
    { ...body, expected_repository: repository, action_account: request.context.account },
    request.signal
  )
  return completed(result.issue_url)
}

async function invite(request: Invocation) {
  const input = await adminForm(request.signal, { key: "invite_user", fields: [{ name: "email", type: "email" }] })
  if (!input) return cancelled
  await recheck(request, "invite_user")
  return completed((await createAdminInvitation(input.email)).message)
}

async function poll(request: Invocation) {
  if (!(await adminForm(request.signal, { key: "start_polling", detail: copy("connectors") }))) return cancelled
  await recheck(request, "start_polling")
  const result = await startPlatformPolling()
  if (!result.connectors.length) return cancelled
  const messages = result.connectors.map(({ name, status }) => i18n.t("admin:settings.polling_" + status, { platform: name })).join("\n")
  if (result.connectors.every((item) => item.status === "error" || item.status === "not_configured")) return { ...cancelled, message: messages }
  return completed(messages)
}

async function fileJob(request: Invocation) {
  const event = await recheck(request, "file_job")
  if (!event || !(await adminForm(request.signal, { key: "file_job", detail: event.label }))) return cancelled
  await recheck(request, "file_job")
  const result = await fileEventJob({ event_type: event.type, event_id: Number(event.id) })
  return completed(result.issue_url ?? (result.job_id ? "JOB-" + result.job_id : result.message))
}

type Run = (request: Invocation) => Promise<Result>
function commands(context: Context): Command[] {
  const common = (id: number, key: string, type?: string) => ({
    key,
    inventory: [id],
    label: copy(key),
    aliases: [] as string[],
    eligible: () => true,
    group: copy(id < 633 ? "admin" : id < 646 ? "administration" : id < 651 ? "user" : "maintenance"),
    icon: id < 646 ? ServerIcon : id < 651 ? TeamIcon : SetupIcon,
    target: !type ? ("global" as const) : context.current?.type === type ? ("current" as const) : ("explicit" as const)
  })
  function action(id: number, key: string, flow: Exclude<Flow, "protected">, run: Run, type?: string, aliases: string[] = []): Command {
    return {
      ...common(id, key, type),
      flow,
      aliases,
      prepare: adapter(
        () => null,
        async (request) => {
          if (!type) await recheck(request, key)
          request.signal.throwIfAborted()
          return run(request)
        }
      )
    }
  }
  function mutation(id: number, key: string, type: string, flow: "confirmation" | "direct" = "confirmation") {
    return action(
      id,
      key,
      flow,
      async (request) => {
        await write(request, key)
        return completed()
      },
      type
    )
  }
  function screen(id: number, key: string, path: string, type?: string): Command {
    return {
      ...common(id, key, type),
      flow: "protected",
      async handoff(request) {
        const choice = await recheck(request, key)
        request.signal.throwIfAborted()
        window.location.assign(routePrefix(context.route) + path + (choice?.id ?? ""))
        return handoff
      }
    }
  }
  function review(id: number, key: string, type: string): Command {
    return {
      ...common(id, key, type),
      flow: "protected",
      async handoff(request) {
        const choice = await recheck(request, key)
        if (!choice) return cancelled
        const values = await adminForm(request.signal, {
          key,
          detail: choice.label + "\n" + copy(key + "_review"),
          destructive: true,
          fields: key === "release_hold" ? [{ name: "reason" }] : []
        })
        if (!values) return cancelled
        await write(request, key, values)
        return { ...handoff, invalidate: ["admin", "jobs", "workflows"] }
      }
    }
  }
  const toggle = (id: number, key: string, operation: Parameters<typeof runConsoleCommand>[0]) =>
    action(id, key, "confirmation", async () => {
      await runConsoleCommand(operation)
      return completed()
    })
  return [
    toggle(614, "pause_polling", "pause_polling"),
    toggle(615, "resume_polling", "unpause_polling"),
    toggle(616, "pause_runs", "pause_runs"),
    toggle(617, "resume_runs", "unpause_runs"),
    screen(618, "enable_permissions", "/admin/console#permissions"),
    screen(619, "disable_permissions", "/admin/console#permissions"),
    action(
      620,
      "clear_github_cache",
      "confirmation",
      async () => {
        const result = await clearGithubCache("")
        if (!result.ok) throw new Error(result.message)
        return completed(result.message)
      },
      undefined,
      [copy("all_users")]
    ),
    screen(621, "restart", "/admin/console#restart"),
    screen(622, "reap_stale_runs", "/admin/console#reaper"),
    screen(623, "kill_process", "/admin/processes/", "process"),
    review(624, "force_fail", "job"),
    review(625, "override_dependencies", "job"),
    mutation(626, "retry_step", "workflow"),
    review(627, "cleanup_workspace", "workflow"),
    review(628, "release_hold", "routing_hold"),
    action(629, "probe_provider", "form", probe),
    action(630, "start_polling", "form-confirmation", poll),
    action(631, "file_job", "picker", fileJob, "event"),
    action(632, "report_issue", "form", report),
    screen(633, "edit_settings", "/settings/edit"),
    screen(634, "clear_secret", "/settings/edit#secrets"),
    screen(635, "edit_features", "/admin/features"),
    screen(636, "environment_policy", "/admin/environment_policy"),
    screen(637, "retention_policy", "/admin/retention_settings"),
    {
      ...common(638, "download_archive", "archive"),
      flow: "protected",
      async handoff(request) {
        const archive = await recheck(request, "download_archive")
        if (!archive || !(await adminForm(request.signal, { key: "download_archive", detail: archive.label }))) return cancelled
        await recheck(request, "download_archive")
        window.location.assign("/api/v1/app/admin/retention_archives/" + archive.id + "/download")
        return handoff
      }
    },
    screen(639, "register_app", "/admin/github_app/register"),
    action(640, "sync_installations", "confirmation", async () =>
      completed((await syncAdminGithubAppInstallations()).enqueued ? undefined : copy("throttled"))
    ),
    action(641, "diagnose_installation", "form", diagnose),
    action(642, "refresh_installation", "confirmation", async () => completed((await refreshInstallations()).message), undefined, [copy("all_installations")]),
    action(646, "invite_user", "form", invite),
    mutation(647, "revoke_invitation", "invitation"),
    screen(648, "edit_user", "/admin/users/", "user"),
    mutation(649, "pause_user", "user"),
    mutation(650, "resume_user", "user"),
    action(651, "discover_tasks", "direct", async () => {
      await discoverMaintenanceTasks()
      return completed()
    }),
    action(652, "start_task", "form-confirmation", startTask, "maintenance_task"),
    mutation(653, "pause_task", "maintenance_task"),
    mutation(654, "resume_task", "maintenance_task"),
    mutation(655, "cancel_task", "maintenance_task"),
    mutation(656, "dismiss_task", "maintenance_task", "direct")
  ]
}
export default { source: "server", commands } satisfies Provider
