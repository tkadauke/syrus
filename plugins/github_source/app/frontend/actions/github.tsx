import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider, type ActionResult, type ActionTarget } from "@app/pluginSdk"
import { postJson } from "@app/api/client"
import { createChat } from "@app/api/chats"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { reviewDelegation, type IssueReviewData } from "../IssueReview"
import i18n from "@app/i18n"

const t = (key: string) => i18n.t("github_source:actions." + key)
const stale = (): ActionResult => ({ status: "cancelled", message: t("stale") })
const completed = (message: string): ActionResult => ({ status: "completed", message, invalidate: ["repositories"] })

function IssueIcon({ className }: { className?: string }) {
  return (
    <svg className={className} aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <circle cx="12" cy="12" r="9" />
      <circle cx="12" cy="12" r="2" />
    </svg>
  )
}

async function resolve({ context, targets, signal }: ActionInvocation, key: string, repository = false) {
  const { account, route, current, selection, focus } = context
  const [target] = targets
  const response = await postJson<{ failed: boolean; rows: (ActionTarget & { label: string })[] }>(
    "/api/v1/app/actions/lookup",
    {
      account,
      route,
      current,
      selection,
      focus,
      provider: "github_source.github",
      command: key,
      query: (repository ? "#" : "@") + target.id
    },
    signal
  )
  if (signal.aborted || response.failed) return
  return response.rows.find(
    (row) => row.type === target.type && row.id === target.id && row.revision === (repository ? target.revision.split("|")[0] : target.revision)
  )
}

async function mutate({ targets, context, signal }: ActionInvocation, operation: "delegate" | "close", bulk: boolean) {
  const repo = targets[0].id.split(":")[0]
  if (!/^\d+$/.test(repo) || targets.some((target) => target.type !== "githubIssue" || !new RegExp("^" + repo + ":\\d+$").test(target.id))) return stale()
  const numbers = targets.map((target) => Number(target.id.split(":")[1]))
  const base = `/api/v1/app/repositories/${repo}/issues`
  let trigger_label: string | undefined
  if (operation === "delegate") {
    const review = await postJson<IssueReviewData>(
      base + "/review",
      {
        account: context.account,
        action_targets: targets,
        issue_numbers: numbers,
        bulk_action: operation
      },
      signal
    )
    if (review.issues.length !== numbers.length || review.issues.some((issue, index) => issue.number !== numbers[index])) return stale()
    trigger_label = await reviewDelegation(review, signal)
    if (!trigger_label || signal.aborted) return { status: "cancelled" } as const
  }
  const payload = bulk ? { issue_numbers: numbers, bulk_action: operation } : { issue_number: numbers[0] }
  const result = await postJson<{ message: string }>(
    base + "/" + (bulk ? "bulk" : operation),
    {
      account: context.account,
      action_targets: targets,
      trigger_label,
      ...payload
    },
    signal
  )
  return completed(result.message)
}

export default {
  source: "server",
  commands(context) {
    const selected = context.selection.some((item) => item.type === "githubIssue")
    const common = (id: number, key: string, repo = false) => ({
      key,
      inventory: [id],
      group: t(repo ? "repository" : "issue"),
      label: t(key),
      aliases: ["GitHub"],
      icon: IssueIcon,
      eligible: () => context.plugins.includes("github_source"),
      target: repo
        ? context.current?.type === "repository"
          ? ("current" as const)
          : ("explicit" as const)
        : selected
          ? ("selection" as const)
          : ("explicit" as const)
    })
    function repository(id: number, key: string, endpoint?: string): ActionCommand {
      return {
        ...common(id, key, true),
        flow: key === "sync" ? "confirmation" : "direct",
        prepare: (request) => async () => {
          const repo = await resolve(request, key, true)
          if (!repo) return stale()
          if (!endpoint) {
            await navigator.clipboard.writeText("https://github.com/" + repo.label + ".git")
            return completed(t("copied"))
          }
          const result = await postJson<{ message: string }>(
            `/api/v1/app/repositories/${repo.id}/${endpoint}`,
            { account: context.account, action_revision: repo.revision },
            request.signal
          )
          return completed(result.message)
        }
      }
    }
    function change(id: number, key: string, operation: "delegate" | "close", bulk: boolean): ActionCommand {
      const command = {
        ...common(id, key),
        target: bulk ? ("selection" as const) : common(id, key).target,

        eligible: () =>
          context.plugins.includes("github_source") && (bulk ? selected && context.selection.length > 1 : !selected || context.selection.length === 1)
      }
      if (operation === "close") return { ...command, flow: "confirmation", prepare: (request) => () => mutate(request, operation, bulk) }
      return {
        ...command,
        flow: "protected",
        async handoff(request) {
          const result = await mutate(request, operation, bulk)
          return { ...result, status: result.status === "completed" ? "handoff" : "cancelled" }
        }
      }
    }
    return [
      repository(238, "poll", "poll"),
      repository(241, "sync", "sync_fork"),
      repository(247, "clone"),
      change(271, "delegate", "delegate", false),
      change(272, "close", "close", false),
      change(273, "delegateSelected", "delegate", true),
      change(274, "closeSelected", "close", true),
      {
        ...common(275, "copy"),
        flow: "direct",
        prepare: (request) => async () => {
          const issue = await resolve(request, "copy")
          if (!issue) return stale()
          await navigator.clipboard.writeText(issueUrl(issue))
          return completed(t("copied"))
        }
      },
      {
        ...common(276, "discuss"),
        flow: "form",
        prepare: actionAdapter(
          (input) => {
            if (typeof input !== "string" || !input.trim()) throw new TypeError(t("message"))
            return input.trim()
          },
          async (request, message) => {
            const issue = await resolve(request, "discuss")
            if (!issue) return stale()
            const result = await createChat({ repositoryId: issue.id.split(":")[0], text: issueUrl(issue) + "\n\n" + message })
            if (request.signal.aborted) return stale()
            window.location.assign(withRoutePrefix(result.redirect_to, routePrefix(window.location.pathname)))
            return { status: "handoff" }
          }
        )
      }
    ]
  }
} satisfies ActionProvider

function issueUrl(issue: ActionTarget & { label: string }) {
  return "https://github.com/" + issue.label.split("#")[0] + "/issues/" + issue.id.split(":")[1]
}
