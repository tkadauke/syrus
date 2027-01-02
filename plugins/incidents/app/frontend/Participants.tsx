import { actorLabel } from "./actorLabel"
import { useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { getJson, postJson } from "@app/api/client"
import { Checkbox } from "@app/components/Checkbox"
import { Button } from "@app/components/Button"
import { Card } from "@app/components/Card"
import { Select } from "@app/components/Select"
import { Input } from "@app/components/Input"
import { useT } from "@app/hooks/useT"

type Repo = { id: number; slug: string }
type Team = {
  responding: boolean
  subscribed: boolean
  readers: number
  lead: string | null
  responders: { key: string; name?: string }[]
  handovers: {
    id: number
    previous_lead: string | null
    target: string
    reason: string
    created_at: string
    user_id: number
    coworker_id: number | null
    actor_kind: string
  }[]
  available?: Repo[]
  can_remove?: boolean
  invitees?: [number, string][]
  invitation?: { id: number; from: number }
}
type Preview = { revision: string; before: number; after: number; new_readers: number; repository: string }

export function useTeam(reference: string) {
  const path = "/api/v1/app/incidents/" + encodeURIComponent(reference) + "/participants"
  const { data, isError } = useQuery({
    queryKey: ["incidents", path],
    queryFn: ({ signal }) => getJson<Team>(path, { signal }),
    gcTime: 0,
    retry: false,
    refetchInterval: 30000
  })
  return { data, isError, path }
}

export function Subscription({ reference }: { reference: string }) {
  const { data, path } = useTeam(reference)
  const { t } = useT("incidents")
  const client = useQueryClient()
  const operation = data?.subscribed ? "unsubscribe" : "subscribe"
  const change = useMutation({
    mutationFn: () => postJson(path, { operation }),
    onSettled: () => client.invalidateQueries({ queryKey: ["incidents", path] })
  })
  if (!data?.responders) return null
  return (
    <>
      <button className="text-text-secondary hover:text-brand" disabled={change.isPending} onClick={() => change.mutate()}>
        {t(operation)}
      </button>
      {change.isError && <p role="alert">{t("teamError")}</p>}
    </>
  )
}

export function Participants({
  reference,
  repositories,
  replyOnly,
  close
}: {
  reference: string
  repositories: Repo[]
  replyOnly?: boolean
  close?: () => void
}) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const { data, isError, path } = useTeam(reference)
  const [selection, setSelection] = useState("")
  const [confirmed, confirm] = useState(false)
  const [handoverId, setHandoverId] = useState(0)
  const [reason, setReason] = useState("")
  const [evidence, setEvidence] = useState("")
  const [kind, id] = selection.split(":")
  const invitation = useMutation({
    mutationFn: (input: { user_id: number } | { request_id: number; accept: boolean }) =>
      postJson("/api/v1/app/incidents/" + reference + "/invitations", input),
    onSuccess: () => {
      setSelection("")
      close?.()
      void client.invalidateQueries({ queryKey: ["incidents"] })
    }
  })
  const preview = useMutation({
    mutationFn: (repository_id: number) => postJson<Preview>(path, { operation: "preview", repository_id })
  })
  const change = useMutation({
    mutationFn: (body: Record<string, string | number>) =>
      body.operation === "expand_audience"
        ? postJson("/api/v1/app/incident_decisions", {
            operation: body.operation,
            incident_id: reference,
            proposal: { repository_id: Number(id) },
            preview_revision: preview.data?.revision,
            rationale: reason,
            evidence,
            idempotency_key: crypto.randomUUID()
          })
        : postJson(path, body),
    onSuccess: () => {
      setSelection("")
      close?.()
      setReason("")
      setEvidence("")
      preview.reset()
    },
    onSettled: () => Promise.all(["incidents", "incidentDecisions"].map((key) => client.invalidateQueries({ queryKey: [key] })))
  })
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data?.responders) return null
  if (data.invitation) {
    const { id, from } = data.invitation
    return (
      <Card>
        <p>{t("commands.invited", { user: from })}</p>
        <p>{t("access", { readers: data.readers })}</p>
        <div className="mt-3 flex flex-wrap gap-2">
          <Button disabled={invitation.isPending} onClick={() => invitation.mutate({ request_id: id, accept: true })}>
            {t("join")}
          </Button>
          <Button variant="secondary" disabled={invitation.isPending} onClick={() => invitation.mutate({ request_id: id, accept: false })}>
            {t("commands.decline")}
          </Button>
        </div>
        {invitation.isError && <p role="alert">{t("teamError")}</p>}
      </Card>
    )
  }
  if (replyOnly) return <p role="alert">{t("unavailable")}</p>
  const label = (key: string) =>
    data.responders.find((person) => person.key === key)?.name || t(key.startsWith("user-") ? "human" : "coworker", { user: key.split("-")[1] })
  const candidates = data.responders.filter((person) => person.key !== data.lead)
  const additions = data.available ?? []
  const requiresConfirmation = Boolean(close && !confirmed)
  const membership = data.responding ? "leave" : "join"
  return (
    <Card>
      <fieldset className="min-w-0 space-y-3" disabled={change.isPending || preview.isPending || invitation.isPending}>
        <legend className="font-semibold">{t("team")}</legend>
        {data.lead && (
          <p>
            {t("lead")} · {label(data.lead)}
          </p>
        )}
        <p>
          {t("responders")} · {data.responders.map((person) => label(person.key)).join(", ")}
        </p>
        {!close && (
          <div className="flex flex-wrap gap-2">
            <Button variant="secondary" onClick={() => change.mutate({ operation: membership })}>
              {t(membership)}
            </Button>
          </div>
        )}
        <p className="text-sm text-text-secondary">{t("access", { readers: data.readers })}</p>
        {data.responding && (
          <>
            <label className="block">
              {t("manage")}
              <Select
                value={selection}
                onChange={(event) => {
                  setHandoverId(data.handovers[0]?.id ?? 0)
                  confirm(false)
                  invitation.reset()
                  setSelection(event.target.value)
                  preview.reset()
                  setReason("")
                  setEvidence("")
                }}
              >
                <option value="">{t("choose")}</option>
                {data.invitees?.map(([person, name]) => (
                  <option key={person} value={"invite:" + person}>
                    {t("invite")} · {name} (#{person})
                  </option>
                ))}
                {candidates.map((person) => (
                  <option key={person.key} value={"handover:" + person.key}>
                    {t("handover")} · {label(person.key)}
                  </option>
                ))}
                {additions.map((repo) => (
                  <option key={repo.id} value={"expand_audience:" + repo.id}>
                    {t("add")} · {repo.slug}
                  </option>
                ))}
                {data.can_remove &&
                  repositories.map((repo) => (
                    <option key={repo.id} value={"remove_repository:" + repo.id}>
                      {t("remove")} · {repo.slug}
                    </option>
                  ))}
              </Select>
            </label>
            {kind === "invite" && (
              <Button disabled={requiresConfirmation} onClick={() => invitation.mutate({ user_id: Number(id) })}>
                {t("invite")}
              </Button>
            )}
            {selection && kind !== "invite" && (
              <label className="block">
                {t("fields.rationale")}
                <Input
                  value={reason}
                  onChange={(event) => {
                    confirm(false)
                    setReason(event.target.value)
                  }}
                />
              </label>
            )}
            {close && selection && kind !== "expand_audience" && (
              <Checkbox label={t("commands.confirmChange", { reference })} checked={confirmed} onChange={(event) => confirm(event.target.checked)} />
            )}
            {kind === "handover" && (
              <Button
                disabled={requiresConfirmation || !reason.trim()}
                onClick={() => change.mutate({ operation: kind, target: id, reason, handover_id: handoverId })}
              >
                {t("handover")}
              </Button>
            )}
            {kind === "remove_repository" && (
              <>
                <p>{t("revocation")}</p>
                <Button
                  variant="danger"
                  disabled={requiresConfirmation || !reason.trim()}
                  onClick={() => change.mutate({ operation: kind, repository_id: Number(id), reason })}
                >
                  {t("remove")}
                </Button>
              </>
            )}
            {kind === "expand_audience" && (
              <>
                <label className="block">
                  {t("fields.evidence")}
                  <Input value={evidence} onChange={(event) => setEvidence(event.target.value)} />
                </label>
                <Button variant="secondary" onClick={() => preview.mutate(Number(id))}>
                  {t("previewAccess")}
                </Button>
                {preview.data && (
                  <div className="space-y-2" role="status">
                    <strong>
                      {preview.data.repository} · {t("delta", { ...preview.data })}
                    </strong>
                    <p>{t("exposure")}</p>
                    <Button disabled={!reason.trim() || !evidence.trim()} onClick={() => change.mutate({ operation: kind })}>
                      {t("request")}
                    </Button>
                  </div>
                )}
              </>
            )}
          </>
        )}
        {invitation.isSuccess && <p role="status">{t("commands.sent")}</p>}
        {(change.isError || preview.isError || invitation.isError) && <p role="alert">{t("teamError")}</p>}
      </fieldset>
      {data.handovers.length > 0 && (
        <details className="mt-3 text-sm">
          <summary>{t("handovers")}</summary>
          {data.handovers.map((row) => (
            <p key={row.id} className="mt-2">
              {row.previous_lead && label(row.previous_lead) + " → "}
              {label(row.target)} · {row.reason}
              <span className="block text-text-secondary">
                {row.coworker_id ? label("coworker-" + row.coworker_id) : t(actorLabel(row), { user: row.user_id })} ·{" "}
                {new Date(row.created_at).toLocaleString()}
              </span>
            </p>
          ))}
        </details>
      )}
    </Card>
  )
}
