import { createEmptyChat } from "../../api/chats"
import { deleteJson, postJson } from "../../api/client"
import i18n from "../../i18n"
import { routePrefix, withRoutePrefix } from "../../lib/routing"
import type { Command, Invocation, Provider, Result, Choice } from "../types"

function RepositoryIcon({ className }: { className?: string }) {
  return (
    <svg className={className} aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="M5 3h14v18H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2ZM3 19q0-2 2-2h14M8 7h7" />
    </svg>
  )
}

const t = (key: string) => i18n.t("settings:repository_actions." + key)
const path = (url: string) => withRoutePrefix(url, routePrefix(window.location.pathname))

function open(url: string) {
  window.location.assign(path(url))
  return { status: "handoff" } as const
}

async function verify({ context, targets, signal }: Invocation, key: string) {
  const [target] = targets
  if (target?.type !== "repository" || !/^[1-9]\d*$/.test(target.id)) return
  const { account, current, focus, selection, route } = context
  const response = await postJson<{ rows: Choice[]; failed: boolean }>(
    "/api/v1/app/actions/lookup",
    {
      provider: "core.repositories",
      command: key,
      query: "#" + target.id,
      account,
      current,
      focus,
      selection,
      route
    },
    signal
  )
  if (!response.failed && !signal.aborted)
    return response.rows.find((row) => row.id === target.id && row.type === target.type && row.revision === target.revision)
}

const cancelled = () => ({ status: "cancelled", message: t("stale") }) as const
const completed = (message?: string): Result => ({
  status: "completed",
  message,
  invalidate: ["repositories", "repository-preview", "repository-readiness", "dashboard"]
})

export default {
  source: "server",
  commands(context) {
    const target = context.current?.type === "repository" ? "current" : "explicit"
    const common = (id: number, key: string, group = "repository") => ({
      key,
      inventory: [id],
      group: t(group),
      label: t(key),
      aliases: [],
      icon: RepositoryIcon,
      eligible: () => true
    })
    function screen(id: number, key: string, url: (id: string) => string, group?: string): Command {
      return {
        ...common(id, key, group),
        target,
        flow: "protected",
        async handoff(request) {
          const repo = await verify(request, key)
          return repo ? open(url(repo.id)) : cancelled()
        }
      }
    }
    const panel = (id: number, key: string, group?: string) => screen(id, key, (repo) => `/repositories/${repo}?operation=${key}`, group)
    function run(id: number, key: string, flow: "confirmation" | "direct", effect: (repo: Choice, request: Invocation) => Promise<Result>): Command {
      return {
        ...common(id, key),
        target,
        flow,
        prepare: (request) => async () => {
          const repo = await verify(request, key)
          return repo ? effect(repo, request) : cancelled()
        }
      }
    }
    function change(id: number, key: string, endpoint: string): Command {
      return run(id, key, "confirmation", async (repo, { context, signal }) => {
        const result = await postJson<{ message?: string }>(
          `/api/v1/app/repositories/${repo.id}/${endpoint}`,
          { action_revision: repo.revision, account: context.account },
          signal
        )
        return completed(result.message)
      })
    }
    function queue(id: number, key: string, paused: boolean): Command {
      return {
        ...common(id, key, "queue"),
        target: "global",
        flow: "confirmation",
        prepare:
          ({ context, signal }) =>
          async () => {
            const result = await postJson<{ message: string }>(
              "/api/v1/app/dashboard/landing_pause",
              { confirmed: true, expected_paused: paused, account: context.account },
              signal
            )
            return completed(result.message)
          }
      }
    }
    return [
      { ...common(236, "add"), target: "global", flow: "protected", handoff: async () => open("/repositories/new") },
      screen(237, "edit", (id) => `/repositories/${id}/edit`),
      change(239, "archive", "archive"),
      change(240, "restore", "unarchive"),
      panel(242, "release"),
      change(244, "probe", "readiness_probe"),
      panel(245, "override"),
      run(246, "copyLink", "direct", async (repo) => {
        await navigator.clipboard.writeText(new URL(path("/repositories/" + repo.id), window.location.origin).href)
        return completed(t("copied"))
      }),
      run(248, "chat", "direct", async (repo, { signal }) => {
        const created = await createEmptyChat(repo.id)
        return signal.aborted ? cancelled() : open(created.redirect_to)
      }),
      screen(249, "job", (id) => "/jobs/new?repository_id=" + id),
      screen(250, "epic", (id) => "/epics/new?repository_id=" + id),
      screen(251, "skill", (id) => `/jobs/new?repository_id=${id}&operation=skill`),
      screen(252, "document", (id) => `/repositories/${id}/documents?operation=document`),
      screen(253, "deleteDocument", (id) => `/repositories/${id}/documents?operation=deleteDocument`),
      screen(254, "download", (id) => `/repositories/${id}/documents?operation=download`),
      change(255, "startPreview", "preview"),
      run(256, "stopPreview", "confirmation", async (repo, { context }) => {
        const result = await deleteJson<{ message: string }>(
          `/api/v1/app/repositories/${repo.id}/preview?account=${context.account}&action_revision=${encodeURIComponent(repo.revision)}`
        )
        return completed(result.message)
      }),
      run(257, "logs", "direct", async (repo) => open(`/repositories/${repo.id}?operation=logs`)),
      panel(258, "preferences"),
      panel(259, "deploy"),
      panel(260, "move"),
      panel(261, "addMember", "access"),
      panel(262, "role", "access"),
      panel(263, "removeMember", "access"),
      panel(264, "grant", "access"),
      panel(265, "editGrant", "access"),
      panel(266, "revoke", "access"),
      panel(267, "addApprover", "access"),
      panel(268, "removeApprover", "access"),
      queue(269, "pauseQueue", false),
      queue(270, "resumeQueue", true)
    ]
  }
} satisfies Provider
