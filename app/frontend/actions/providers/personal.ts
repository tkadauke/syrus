import { deleteJson, getJson, patchJson, postJson } from "../../api/client"
import type { TagsPayload } from "../../api/tags"
import type { ThemePayload, ThemesPayload } from "../../api/themes"
import type { NotificationsPayload } from "../../api/notifications"
import { TEAM_MEMBERSHIP_ROLES } from "../../api/adminTeams"
import { GearIcon } from "../../components/GearIcon"
import i18n from "../../i18n"
import { personalOwner } from "../PersonalActions"
import type { Command, Context, Flow, Invocation, Provider, Result, Target } from "../types"

const t = (key: string) => i18n.t("personal." + key)
type Owner = NonNullable<ReturnType<typeof personalOwner>>
type Request = Invocation & { owner: Owner; title: string; target: Target }
type Operation = (request: Request) => Promise<Result>
const cancelled = { status: "cancelled" } as const

function path(request: Invocation, resource: string, target = request.targets[0]) {
  const query = new URLSearchParams({ action_account: String(request.context.account) })
  if (target) query.set("action_revision", target.revision)
  return "/api/v1/app/" + resource + "?" + query
}

async function updated({ owner }: Request, key: string[]) {
  await owner.client.invalidateQueries({ queryKey: key })
  return { status: "completed", invalidate: key } as const
}

const inbox: Operation = async (request) => {
  const data = await getJson<NotificationsPayload>(path(request, "notifications") + "&pagination=false", { signal: request.signal })
  request.signal.throwIfAborted()
  request.owner.client.setQueryData(["notifications"], data)
  return { status: "completed" }
}

const markAll: Operation = async (request) => {
  await postJson(path(request, "notifications/mark_all_read"))
  return updated(request, ["notifications"])
}

const markRead: Operation = async (request) => {
  await patchJson(path(request, `notifications/${request.target.id}/mark_read`))
  return updated(request, ["notifications"])
}

const saveTag: Operation = async (request) => {
  const { owner, title, signal, target } = request
  const { tags, palette } = await getJson<TagsPayload>(path(request, "tags"), { signal })
  const tag = tags.find((item) => String(item.id) === target?.id)
  if (target && !tag) return cancelled
  const values = await owner.ask(
    {
      title,
      field: "name",
      initial: tag?.name,
      detail: tag?.name,
      select: t("color"),
      options: tag ? undefined : palette.map((color) => ({ label: color.label, value: color.key }))
    },
    signal
  )
  if (!values || signal.aborted) return cancelled
  if (tag) await patchJson(path(request, "tags/" + tag.id), { tag: { name: values.text } })
  else await postJson(path(request, "tags"), { tag: { name: values.text, color: values.option } })
  return updated(request, ["tags"])
}

const deleteTag: Operation = async (request) => {
  await deleteJson(path(request, "tags/" + request.target.id))
  return updated(request, ["tags"])
}

const teams = ["admin", "teams"]
const saveTeam: Operation = async (request) => {
  const { owner, title, signal, target } = request
  const resource = target ? "teams/" + target.id : "teams"
  const initial = target ? (await getJson<{ team: { name: string } }>(path(request, resource), { signal })).team.name : undefined
  const values = await owner.ask({ title, field: "name", initial, detail: initial }, signal)
  if (!values || signal.aborted) return cancelled
  await (target ? patchJson : postJson)(path(request, resource), { team: { name: values.text } })
  return updated(request, teams)
}

const deleteTeam: Operation = async (request) => {
  await deleteJson(path(request, "teams/" + request.target.id))
  if (!request.signal.aborted) request.owner.deletedTeam?.()
  return updated(request, teams)
}

const addMember: Operation = async (request) => {
  const { owner, title, target, signal } = request
  const resource = "teams/" + target.id
  const { team } = await getJson<{ team: { name: string } }>(path(request, resource), { signal })
  const values = await owner.ask(
    {
      title,
      detail: team.name,
      field: "email",
      select: t("role"),
      options: TEAM_MEMBERSHIP_ROLES.map((value) => ({ value, label: i18n.t("admin:teams.role_" + value) }))
    },
    signal
  )
  if (!values || signal.aborted) return cancelled
  await postJson(path(request, resource + "/memberships"), { email: values.text, role: values.option })
  return updated(request, teams)
}

function membership(request: Request) {
  const [team, member] = request.target.id.split("/")
  return path(request, `teams/${team}/memberships/${member}`)
}

const changeRole: Operation = async (request) => {
  const current = request.target.revision.split("/").at(-1)
  const role = TEAM_MEMBERSHIP_ROLES.find((value) => value !== current)
  if (!role || !TEAM_MEMBERSHIP_ROLES.some((value) => value === current)) return cancelled
  await patchJson(membership(request), { role })
  return updated(request, teams)
}

const removeMember: Operation = async (request) => {
  await deleteJson(membership(request))
  return updated(request, teams)
}

async function source(request: Request) {
  const { theme } = await getJson<ThemePayload>(path(request, "themes/" + request.target.id), { signal: request.signal })
  request.signal.throwIfAborted()
  return theme
}

const copyTheme: Operation = async (request) => {
  const { owner, signal, title, target } = request
  const themes = target ? [await source(request)] : (await getJson<ThemesPayload>(path(request, "themes") + "&full=1", { signal })).themes
  const values = await owner.ask(
    {
      title,
      field: "name",
      select: t("source"),
      options: themes.map((theme) => ({ value: String(theme.id), label: theme.name, theme }))
    },
    signal
  )
  const base = themes.find((theme) => String(theme.id) === values?.option)
  if (!values || signal.aborted || !base?.action_revision) return cancelled
  const url = path(request, "themes", { type: "theme", id: values.option, revision: base.action_revision })
  await postJson(url, { submission_key: crypto.randomUUID(), source_id: base.id, theme: { name: values.text } })
  return updated(request, ["themes"])
}

const editTheme: Operation = async (request) => {
  const theme = await source(request)
  if (!request.owner.editTheme || theme.built_in) return cancelled
  request.owner.editTheme(theme)
  return { status: "handoff" }
}

const deleteTheme: Operation = async (request) => {
  await deleteJson(path(request, "themes/" + request.target.id))
  await request.owner.client.invalidateQueries({ queryKey: ["bootstrap"] })
  return updated(request, ["themes"])
}

const reorderThemes: Operation = async (request) => {
  const { owner, title, signal } = request
  const { themes } = await getJson<ThemesPayload>(path(request, "themes") + "&full=1", { signal })
  const order = themes.filter((theme) => !theme.built_in)
  if (order.length < 2) return cancelled
  const values = await owner.ask({ title, order }, signal)
  if (!values || signal.aborted) return cancelled
  await patchJson(path(request, "themes/reorder"), {
    ids: values.order.map((theme) => theme.id),
    action_order: [...order].sort((a, b) => a.id - b.id).map((item) => [String(item.id), item.action_revision])
  })
  return updated(request, ["themes"])
}

const exportTheme: Operation = async (request) => {
  const { name, slug, tokens } = await source(request)
  const link = document.createElement("a")
  link.download = slug + ".json"
  link.href = URL.createObjectURL(new Blob([JSON.stringify({ name, tokens }, null, 2)], { type: "application/json" }))
  try {
    link.click()
  } finally {
    setTimeout(() => URL.revokeObjectURL(link.href), 0)
  }
  return { status: "completed" }
}

function commands(context: Context): Command[] {
  const surface = context.focus?.type
  function row(id: number, group: string, key: string, type: string | null, flow: Exclude<Flow, "protected">, run: Operation): Command {
    const label = t(key)
    return {
      key,
      group: t(group),
      label,
      aliases: [],
      icon: GearIcon,
      inventory: [id],
      flow,
      target: !type ? "global" : context.current?.type === type ? "current" : "explicit",
      eligible: (scope) => scope.focus?.type === surface && !!personalOwner(scope),
      prepare: (invocation) => async () => {
        const owner = personalOwner(invocation.context)
        const target = invocation.targets[0]
        if (!owner || invocation.signal.aborted) return cancelled
        const validId = type === "membership" ? /^\d+\/\d+$/ : /^\d+$/
        if (type && (target?.type !== type || !validId.test(target.id))) return cancelled
        return run({ ...invocation, title: label, owner, target })
      }
    }
  }
  function chooseTheme(id: number, key: string, run: Operation): Command {
    return { ...row(id, "theme", key, "theme", "picker", run), key: key + "_from", target: "explicit" }
  }
  const surfaces: Record<string, () => Command[]> = {
    inbox: () => [
      row(510, "notifications", "mark_all_read", null, "confirmation", markAll),
      row(511, "notifications", "mark_read", "notification", "picker", markRead),
      row(512, "notifications", "refresh_inbox", null, "direct", inbox)
    ],
    theme_editor: () => [
      row(513, "theme", "create_theme", null, "form", copyTheme),
      row(514, "theme", "edit_theme", "theme", "form", editTheme),
      row(515, "theme", "delete_theme", "theme", "confirmation", deleteTheme),
      row(516, "theme", "reorder_themes", null, "form", reorderThemes),
      row(517, "theme", "duplicate_theme", "theme", "form", copyTheme),
      row(518, "theme", "export_theme", "theme", "direct", exportTheme),
      ...(context.current?.type === "theme" ? [chooseTheme(517, "duplicate_theme", copyTheme), chooseTheme(518, "export_theme", exportTheme)] : [])
    ],
    team_manager: () => [
      row(519, "team", "create_team", null, "form", saveTeam),
      row(520, "team", "edit_team", "team", "form", saveTeam),
      row(521, "team", "delete_team", "team", "confirmation", deleteTeam),
      row(522, "team", "add_member", "team", "form", addMember),
      row(523, "team", "change_role", "membership", "form-confirmation", changeRole),
      row(524, "team", "remove_member", "membership", "form-confirmation", removeMember)
    ],
    tag_manager: () => [
      row(525, "tag", "new_tag", null, "form", saveTag),
      row(526, "tag", "rename_tag", "tag", "form", saveTag),
      row(527, "tag", "delete_tag", "tag", "confirmation", deleteTag)
    ]
  }
  return surfaces[surface ?? ""]?.() ?? []
}

export default { source: "server", commands } satisfies Provider
