import type { Source } from "./Work"
import { useState, type FormEvent } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useNavigate } from "react-router-dom"
import { getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Input } from "@app/components/Input"
import { Checkbox } from "@app/components/Checkbox"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import type { Request } from "./Decisions"

const path = "/api/v1/app/incident_decisions"
type Options = { leads?: { id: number; name: string | null; repository_ids: number[] }[]; user_id: number; repositories: { id: number; slug: string }[] }
type Draft = { proposal: Record<string, string | number | number[]>; rationale: string; evidence: string }
type Preview = {
  revision: string
  audience: { repositories: string[]; readers: number }
  matches: {
    display_id: string
    title: string
    web_path: string
    state: string
    active_report: boolean
    reasons: string[]
    snippet?: string
    signed_lesson?: string
    review_path?: string
  }[]
}

type Attachment = { incident_id: string; evidence: string }
type Confirmation = { revision: string; display_id: string; title: string; readers: number }

const times = ["detected_at", "started_at", "impact_ended_at", "window_start", "window_end"]
export function localTime(value: string) {
  if (!value) return ""
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return ""
  return new Date(date.getTime() - date.getTimezoneOffset() * 60000).toISOString().slice(0, 19)
}

export function Filing({ row, repositoryId, close, origin }: { origin?: Source; row?: Request; repositoryId?: string; close: () => void }) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const navigate = useNavigate()
  const [level, setLevel] = useState(String(row?.proposal.level ?? "L3"))
  const [template, setTemplate] = useState(String(row?.proposal.template ?? "migration"))
  const [selected, setSelected] = useState(row?.repository_ids ?? (repositoryId ? [Number(repositoryId)] : []))
  const [key] = useState(() => crypto.randomUUID())
  const planned = level === "L4"
  const options = useQuery({
    queryKey: ["incidentDecisions", "options"],
    queryFn: ({ signal }) => getJson<Options>(path + "/options", { signal }),
    gcTime: 0,
    retry: false
  })
  const preview = useMutation({
    mutationFn: (draft: Draft) => postJson<Preview>(path + "/preview", { ...draft, ...origin }),
    retry: false
  })
  const [destination, setDestination] = useState("")
  const [target, setTarget] = useState("")
  const [excerpt, setExcerpt] = useState("")
  const source = { replaces_id: row?.id, replaces_revision: row?.revision }
  const attachment = useMutation({
    mutationFn: (selection: Attachment) => postJson<Confirmation>(path + "/preview_attachment", { ...source, ...selection }),
    retry: false
  })
  const file = useMutation({
    mutationFn: () => {
      const confirmation = attachment.data ? attachment : preview
      return postJson<{ event: { result_incident_id: number } }>(path + (attachment.data ? "/attach" : "/file"), {
        ...confirmation.variables,
        ...(!attachment.data && origin),
        revision: confirmation.data?.revision,
        idempotency_key: key,
        ...source
      })
    },
    retry: false,
    onSuccess: ({ event }) => {
      void client.invalidateQueries({ queryKey: ["incidentDecisions"] })
      void client.invalidateQueries({ queryKey: ["incidents"] })
      navigate("/incidents/INC-" + event.result_incident_id)
    }
  })
  if (options.isPending) return <Skeleton className="h-16" />
  if (!options.data?.repositories.length)
    return (
      <p role="alert">
        {t("noAccess")}{" "}
        <Button variant="secondary" onClick={close}>
          {t("cancel")}
        </Button>
      </p>
    )
  const operator = options.data.user_id
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    const proposal: Draft["proposal"] = { repository_ids: data.getAll("repository_ids").map(Number) }
    for (const [name, raw] of data.entries()) {
      const value = String(raw).trim()
      if (!value || ["repository_ids", "evidence", "rationale"].includes(name)) continue
      proposal[name] = times.includes(name) ? new Date(value).toISOString() : name === "lead_user_id" ? Number(value) : value
    }
    preview.mutate({
      proposal,
      evidence: String(data.get("evidence")).trim() || String(proposal.impact || proposal.objective),
      rationale: String(data.get("rationale")).trim() || String(proposal.title)
    })
  }
  function field(name: string, required = false) {
    const value = String(row?.proposal[name] ?? (name === "evidence" ? row?.evidence : name === "rationale" ? row?.rationale : "") ?? "")
    return (
      <label className="block min-w-0 space-y-1" key={name}>
        <span>
          {t("fields." + name)}
          {required && " *"}
        </span>
        {times.includes(name) ? (
          <Input type="datetime-local" step="1" name={name} required={required} defaultValue={localTime(value)} />
        ) : name === "title" || name === "environment" ? (
          <Input name={name} required={required} maxLength={255} defaultValue={value} />
        ) : (
          <Textarea name={name} required={required} defaultValue={value} />
        )}
      </label>
    )
  }
  return (
    <Card>
      {origin && (
        <p>
          {t("addLink")} · {t("resources." + origin.from)} #{origin.ref} ·{" "}
          {t("relations." + (origin.relation ?? (origin.from === "failure" ? "detected" : "evidence")))}
        </p>
      )}
      <form onSubmit={submit} className="space-y-4 break-words">
        <fieldset disabled={preview.isPending || file.isPending} hidden={!!preview.data} className="min-w-0 space-y-3">
          <legend className="font-semibold">{t("file")}</legend>
          {field("title", true)}
          <div className="grid gap-3 sm:grid-cols-2">
            <label>
              {t("fields.level")}
              <Select name="level" value={level} onChange={(e) => setLevel(e.target.value)}>
                {["L1", "L2", "L3", "L4"]
                  .filter((level) => level !== "L4" || origin?.from !== "incident")
                  .map((l) => (
                    <option key={l} value={l}>
                      {l} · {t(l)}
                    </option>
                  ))}
              </Select>
            </label>
            <label>
              {t("fields.lead_user_id")}
              <Select name="lead_user_id" defaultValue={String(row?.proposal.lead_user_id ?? operator)} required>
                <option value={operator}>{t("human", { user: operator })}</option>
                {options.data.leads
                  ?.filter((lead) => lead.id !== operator && lead.repository_ids.some((id) => selected.includes(id)))
                  .map((lead) => (
                    <option key={lead.id} value={lead.id}>
                      {lead.name} · {t("human", { user: lead.id })}
                    </option>
                  ))}
              </Select>
            </label>
          </div>
          <fieldset className="min-w-0">
            <legend>{t("audience")} *</legend>
            <div className="max-h-44 overflow-y-auto">
              {options.data.repositories.map((repo) => (
                <label key={repo.id} className="flex items-center gap-2 py-1">
                  <Checkbox
                    name="repository_ids"
                    value={repo.id}
                    checked={selected.includes(repo.id)}
                    onChange={(event) => setSelected(event.target.checked ? [...selected, repo.id] : selected.filter((id) => id !== repo.id))}
                  />
                  <span className="min-w-0">{repo.slug}</span>
                </label>
              ))}
            </div>
          </fieldset>
          {planned ? (
            <>
              <label>
                {t("fields.template")}
                <Select name="template" value={template} onChange={(event) => setTemplate(event.target.value)}>
                  <option value="migration">{t("migration")}</option>
                  <option value="exercise">{t("exercise")}</option>
                </Select>
              </label>
              <p className="text-sm text-text-secondary">{t("guidance." + template)}</p>
              {field("objective", true)}
              <div className="grid gap-3 sm:grid-cols-2">
                {field("window_start", true)}
                {field("window_end", true)}
              </div>
              {field("success_criteria", true)}
              {field("abort_conditions", true)}
              {field("rollback_plan", true)}
              {field("outcome")}
            </>
          ) : (
            <>
              {field("impact", true)}
              <p className="text-sm text-text-secondary">{t("unknown")}</p>
              <div className="grid gap-3 sm:grid-cols-2">
                {field("started_at")}
                {field("impact_ended_at")}
                {field("detected_at")}
                {field("environment")}
              </div>
              {field("symptoms")}
              {field("cause")}
            </>
          )}
          {field("source_links")}
          {field("evidence")}
          {field("rationale")}
          <div className="flex flex-wrap gap-2">
            <Button type="submit">{t("preview")}</Button>
            <Button variant="secondary" onClick={close}>
              {t("cancel")}
            </Button>
          </div>
        </fieldset>
        {preview.isError && <p role="alert">{t("invalid")}</p>}
        {preview.data && preview.variables && !target && (
          <>
            <h3 className="font-semibold">{t("preview")}</h3>
            <p>
              {t("audience")} · {preview.data.audience.repositories.join(", ")} ({preview.data.audience.readers})
            </p>
            <dl className="space-y-2">
              {Object.entries({ ...preview.variables.proposal, evidence: preview.variables.evidence, rationale: preview.variables.rationale })
                .filter(([name]) => name !== "repository_ids")
                .map(([name, value]) => (
                  <div key={name}>
                    <dt className="text-sm text-text-secondary">{t("fields." + name)}</dt>
                    <dd className="whitespace-pre-wrap">{name === "template" ? t(String(value)) : value}</dd>
                  </div>
                ))}
            </dl>
            <h4 className="font-semibold">{t("related.heading")}</h4>
            {preview.data.matches.length === 0 && <p>{t("empty")}</p>}
            <label>
              {t("destination")}
              <Input value={destination} onChange={(event) => setDestination(event.target.value.trim())} />
            </label>
            {destination && (
              <Button
                variant="secondary"
                disabled={file.isPending}
                onClick={() => {
                  setTarget(destination)
                  setExcerpt(preview.variables?.evidence ?? "")
                  file.reset()
                }}
              >
                {t("selectEvidence", { id: destination })}
              </Button>
            )}
            {preview.data.matches.map((match) => (
              <div key={match.display_id} className="flex flex-wrap items-center justify-between gap-2">
                <div className="min-w-0 flex-1 basis-60 space-y-1 [overflow-wrap:anywhere]">
                  <Link className="font-medium text-brand hover:underline" target="_blank" rel="noopener noreferrer" to={match.web_path}>
                    {match.display_id} · {match.title}
                  </Link>
                  <p className="text-sm text-text-secondary">
                    {[
                      match.active_report ? t("related.live") : t(match.state),
                      ...match.reasons.filter((reason) => reason !== "signed_lesson").map((reason) => t("related." + reason))
                    ].join(" · ")}
                  </p>
                  {match.snippet && <p className="text-sm">{match.snippet}</p>}
                  {match.review_path && (
                    <p className="border-l-2 border-border pl-2 text-sm">
                      <Link to={match.review_path} target="_blank" rel="noopener noreferrer" className="font-medium text-brand hover:underline">
                        {t("related.signed_lesson")}
                      </Link>
                      {" · "}
                      {match.signed_lesson}
                    </p>
                  )}
                </div>
                {match.active_report && (
                  <Button
                    variant="secondary"
                    disabled={file.isPending}
                    onClick={() => {
                      setTarget(match.display_id)
                      setExcerpt(preview.variables?.evidence ?? "")
                      file.reset()
                    }}
                  >
                    {t("selectEvidence", { id: match.display_id })}
                  </Button>
                )}
              </div>
            ))}
            <div className="flex flex-wrap gap-2">
              <Button disabled={file.isPending} onClick={() => file.mutate()}>
                {t("file")}
              </Button>
              <Button
                variant="secondary"
                disabled={file.isPending}
                onClick={() => {
                  preview.reset()
                  file.reset()
                }}
              >
                {t("edit")}
              </Button>
            </div>
            {file.isError && <p role="alert">{t("failed")}</p>}
          </>
        )}
        {target && (
          <section className="space-y-3">
            <h3 className="font-semibold">{t("selectEvidence", { id: target })}</h3>
            {attachment.data ? (
              <>
                <p>
                  {attachment.data.display_id} · {attachment.data.title}
                </p>
                <p>{t("shareEvidence", { count: attachment.data.readers })}</p>
                <p className="whitespace-pre-wrap">{attachment.variables.evidence}</p>
                <Button disabled={file.isPending} onClick={() => file.mutate()}>
                  {t("attach_evidence")}
                </Button>
              </>
            ) : (
              <>
                <label className="block">
                  {t("excerpt")}
                  <Textarea value={excerpt} disabled={attachment.isPending} onChange={(event) => setExcerpt(event.target.value)} />
                </label>
                <Button disabled={attachment.isPending || !excerpt.trim()} onClick={() => attachment.mutate({ incident_id: target, evidence: excerpt.trim() })}>
                  {t("previewEvidence")}
                </Button>
              </>
            )}
            <Button
              variant="secondary"
              disabled={file.isPending || attachment.isPending}
              onClick={() => {
                if (!attachment.data) setTarget("")
                attachment.reset()
                file.reset()
              }}
            >
              {t(attachment.data ? "edit" : "cancel")}
            </Button>
            {(attachment.isError || file.isError) && <p role="alert">{t("failed")}</p>}
          </section>
        )}
      </form>
    </Card>
  )
}
