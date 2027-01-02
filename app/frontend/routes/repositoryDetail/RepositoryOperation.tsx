import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useState, type FormEvent } from "react"
import { postJson } from "../../api/client"
import {
  createRepositoryMembership,
  deleteRepositoryMembership,
  fetchRepositoryMemberships,
  REPOSITORY_MEMBERSHIP_ROLES,
  updateRepositoryMembershipRole,
  type RepositoryMembershipRole
} from "../../api/repositoryMemberships"
import { createRepositoryTeamGrant, deleteRepositoryTeamGrant, updateRepositoryTeamGrantRole } from "../../api/repositoryTeamGrants"
import { createRepositoryFinalApprover, deleteRepositoryFinalApprover, fetchRepositoryFinalApprovers } from "../../api/repositoryFinalApprovers"
import { Button } from "../../components/Button"
import { PanelMessage } from "../../components/PanelMessage"
import { Input } from "../../components/Input"
import { Select } from "../../components/Select"
import { useT } from "../../hooks/useT"
import { useConfirm } from "../../hooks/useConfirm"
import { errorMessage } from "../../lib/errorMessage"

type Values = { repo: number; id: number; name: string; role: RepositoryMembershipRole }
type Operation = {
  select?: "members" | "grants" | "approvers"
  field?: "email" | "team" | "sha"
  role?: boolean
  destructive?: boolean
  save(values: Values): Promise<unknown>
}

const operations: Record<string, Operation> = {
  deploy: { field: "sha", save: ({ repo, name }) => postJson(`/api/v1/app/repositories/${repo}/deploy`, { sha: name }) },
  addMember: { field: "email", role: true, save: ({ repo, name, role }) => createRepositoryMembership(repo, { email: name, role }) },
  role: { select: "members", role: true, save: ({ repo, id, role }) => updateRepositoryMembershipRole(repo, id, role) },
  removeMember: { select: "members", destructive: true, save: ({ repo, id }) => deleteRepositoryMembership(repo, id) },
  grant: { field: "team", role: true, save: ({ repo, name, role }) => createRepositoryTeamGrant(repo, { team_name: name, role }) },
  editGrant: { select: "grants", role: true, save: ({ repo, id, role }) => updateRepositoryTeamGrantRole(repo, id, role) },
  revoke: { select: "grants", destructive: true, save: ({ repo, id }) => deleteRepositoryTeamGrant(repo, id) },
  addApprover: { field: "email", save: ({ repo, name }) => createRepositoryFinalApprover(repo, name) },
  removeApprover: { select: "approvers", destructive: true, save: ({ repo, id }) => deleteRepositoryFinalApprover(repo, id) }
}

export function isRepositoryOperation(key: string) {
  return Object.hasOwn(operations, key) || ["logs", "preferences", "move", "release"].includes(key)
}

export function RepositoryOperation({ repo, slug, operation }: { repo: number; slug: string; operation: string }) {
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  const client = useQueryClient()
  const action = operations[operation]
  const [name, setName] = useState("")
  const [selected, setSelected] = useState("")
  const [role, setRole] = useState<RepositoryMembershipRole>("read")
  const members = useQuery({
    queryKey: ["repositories", String(repo), "memberships"],
    queryFn: () => fetchRepositoryMemberships(String(repo)),
    enabled: action?.select === "members" || action?.select === "grants"
  })
  const approvers = useQuery({
    queryKey: ["repositories", repo, "final_approvers"],
    queryFn: () => fetchRepositoryFinalApprovers(repo),
    enabled: action?.select === "approvers"
  })
  const save = useMutation({
    mutationFn: (values: Values) => action.save(values),
    onSuccess: () => client.invalidateQueries({ queryKey: ["repositories"] })
  })
  if (!action) return null
  const memberships = members.data?.memberships ?? []
  const admins = memberships.filter((member) => member.role === "admin")
  const options = {
    members: members.data?.memberships
      .filter((member) => member.role !== "admin" || admins.length > 1)
      .map((m) => ({ id: m.id, label: m.user.email_address + " · " + t("repository_memberships.role_" + m.role) })),
    grants: members.data?.team_grants.map((g) => ({ id: g.id, label: g.team.name + " · " + t("repository_memberships.role_" + g.role) })),
    approvers: approvers.data?.final_approvers.map((a) => ({ id: a.id, label: a.user.email_address }))
  }
  const choices = action.select ? options[action.select] : undefined
  const choice = choices?.find((item) => String(item.id) === selected)
  const label = t("repository_actions." + operation)
  const error = save.error || members.error || approvers.error
  async function submit(event: FormEvent) {
    event.preventDefault()
    if (save.isPending || save.isSuccess || (action.select && !choice)) return
    const values = { repo, id: choice?.id ?? 0, name: name.trim(), role }
    const message = [label, slug, choice?.label || values.name || t("repository_actions.head"), action.role && t("repository_memberships.role_" + role)]
      .filter(Boolean)
      .join(" · ")
    if (operation === "addMember" || (await confirm({ message, confirmLabel: label, destructive: action.destructive }))) save.mutate(values)
  }
  return (
    <form onSubmit={submit} className="mx-auto max-w-xl space-y-4 rounded-lg border border-border p-5">
      <h2 className="text-lg font-semibold">{label}</h2>
      {action.select ? (
        <label className="block">
          {t("repository_actions." + action.select)}
          <Select required value={selected} onChange={(e) => setSelected(e.target.value)}>
            <option value="">—</option>
            {choices?.map((item) => (
              <option key={item.id} value={item.id}>
                {item.label}
              </option>
            ))}
          </Select>
        </label>
      ) : null}
      {action.field ? (
        <label className="block">
          {t("repository_actions." + action.field)}
          <Input
            type={action.field === "email" ? "email" : "text"}
            required={action.field !== "sha"}
            pattern={action.field === "sha" ? "[a-fA-F0-9]{7,64}" : undefined}
            value={name}
            onChange={(e) => setName(e.target.value)}
          />
        </label>
      ) : null}
      {action.role ? (
        <label className="block">
          {t("repository_memberships.role_label")}
          <Select value={role} onChange={(e) => setRole(e.target.value as RepositoryMembershipRole)}>
            {REPOSITORY_MEMBERSHIP_ROLES.map((value) => (
              <option key={value} value={value}>
                {t("repository_memberships.role_" + value)}
              </option>
            ))}
          </Select>
        </label>
      ) : null}
      {error ? <PanelMessage tone="error">{errorMessage(error, t("repository_actions.stale"))}</PanelMessage> : null}
      {!save.isSuccess && choices?.length === 0 ? <PanelMessage>{t("repository_actions.stale")}</PanelMessage> : null}
      {save.isSuccess ? (
        <PanelMessage>{t("repository_actions.done")}</PanelMessage>
      ) : (
        <Button type="submit" disabled={save.isPending || (!!action.select && !choice)}>
          {label}
        </Button>
      )}
      {dialog}
    </form>
  )
}
