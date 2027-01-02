import { actorLabel } from "./actorLabel"
import { Evidence } from "./Timeline"
import { useState, useEffect } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import { Prevention, type PreventionPage } from "./Prevention"

type Version = {
  id: number
  signed: boolean
  fields: Record<string, string>
  actor: { user_id: number; actor_kind: string; run_id?: number | null; created_at: string }
  rationale: string
  evidence: string
}
type Page = PreventionPage & {
  revision: string
  editable: boolean
  current_id: number | null
  versions: Version[]
  next_before: number | null
  current_draft: Version | null
  planned: boolean
  readers: number
  required: string[]
  choices: number[]
  suggestions: { field: string; value: string }[]
}

const prevention = ["components", "paths", "failure_conditions", "warning_signs", "safeguards", "regression_tests"]

export function Review({
  reference,
  reveal,
  startDraft,
  close
}: {
  startDraft?: boolean
  close?: () => void
  reference: string
  reveal?: (id: number) => void
}) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const base = "/api/v1/app/incidents/" + reference
  const [before, setBefore] = useState<number | null>(null)
  const url = base + "/review" + (before ? "?before=" + before : "")
  const [editing, setEditing] = useState<{ revision: string; version?: Version }>()
  const { data, isError } = useQuery({
    queryKey: ["incidents", "review", reference, before],
    queryFn: ({ signal }) => getJson<Page>(url, { signal }),
    retry: false,
    gcTime: 0,
    refetchInterval: 15000
  })
  const change = useMutation({
    gcTime: 0,
    mutationFn: ({ request, body }: { request: boolean; body: Record<string, unknown> }) =>
      postJson<{ request_id: number }>(base + "/review" + (request ? "/request" : ""), { payload: { ...body, idempotency_key: crypto.randomUUID() } }),
    onSuccess: async (result, { request }) => {
      setEditing(undefined)
      close?.()
      await Promise.all(["incidents", "incidentDecisions"].map((key) => client.invalidateQueries({ queryKey: [key] })))
      if (request) reveal?.(result.request_id)
    }
  })
  useEffect(() => {
    if (startDraft && data?.editable && !editing)
      setEditing({ revision: data.revision, version: data.current_draft ?? data.versions.find((v) => v.id === data.current_id) })
  }, [startDraft, data, editing])
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data) return <Skeleton className="h-16" />
  const current = data.current_draft ?? data.versions.find((v) => v.id === data.current_id)
  const missing = data.required.filter((name) => !current?.fields[name]?.trim())
  const analysis = data.required.filter((name) => name !== "lesson" && !prevention.includes(name) && name !== "investigation")
  const stale = editing && editing.revision !== data.revision
  function input(name: string) {
    const version = editing?.version
    return (
      <label key={name} className="block min-w-0">
        {t("fields." + name)}
        {data?.required.includes(name) && " *"}
        {name === "uncertainty" ? (
          <Select name={name} defaultValue={version?.fields[name] ?? ""}>
            <option value="">—</option>
            <option value="known">{t("causeKnown")}</option>
            <option value="unknown">{t("causeUnknown")}</option>
          </Select>
        ) : (
          <Textarea
            rows={2}
            name={name}
            required={name === "rationale" || name === "evidence"}
            defaultValue={name === "rationale" || name === "evidence" ? version?.[name] : version?.fields[name]}
          />
        )}
      </label>
    )
  }
  return (
    <>
      <Card>
        <div className="space-y-3">
          <p>{t(data.planned ? "debrief" : "reviewHelp")}</p>
          {!before && data.editable && !editing && (
            <>
              {!close && (
                <Button
                  onClick={() => {
                    change.reset()
                    setEditing({ revision: data.revision, version: current })
                  }}
                >
                  {t(current ? "reviseReview" : "draft_review")}
                </Button>
              )}
              {current &&
                (missing.length ? (
                  <p>{t("missingReview", { fields: missing.map((key) => t("fields." + key)).join(", ") })}</p>
                ) : (
                  <form
                    key={data.revision}
                    className="space-y-2"
                    onSubmit={(event) => {
                      event.preventDefault()
                      const choice = new FormData(event.currentTarget).get("choice")
                      change.mutate({
                        request: true,
                        body: {
                          revision: data.revision,
                          review_revision: current.id,
                          follow_up_id: choice ? Number(choice) : undefined,
                          rationale: current.rationale,
                          evidence: current.evidence
                        }
                      })
                    }}
                  >
                    {!data.planned && (
                      <label className="block">
                        {t("fields.follow_up")}
                        <Select className="w-full min-w-0 max-w-full" name="choice" required defaultValue="">
                          <option value="">—</option>
                          {data.follow_ups.map(
                            (item) =>
                              item.id &&
                              data.choices.includes(item.id) && (
                                <option key={item.id} value={item.id}>
                                  #{item.id} · {item.job_id && "JOB-" + item.job_id + " · "}
                                  {t("prevention." + item.status)} · {item.rationale || item.due_on}
                                </option>
                              )
                          )}
                        </Select>
                      </label>
                    )}
                    <Button type="submit" disabled={change.isPending || (!data.planned && !data.choices.length)}>
                      {t("requestReview", { id: current.id })}
                    </Button>
                  </form>
                ))}
            </>
          )}
          {editing && (
            <form
              onSubmit={(event) => {
                event.preventDefault()
                const { rationale, evidence, ...fields } = Object.fromEntries(new FormData(event.currentTarget))
                change.mutate({
                  request: false,
                  body: {
                    revision: editing.revision,
                    rationale,
                    evidence,
                    fields: Object.fromEntries(Object.entries(fields).filter(([, value]) => String(value).trim()))
                  }
                })
              }}
            >
              <p className="text-sm">
                {t("access", { readers: data.readers })} {t("reviewRequired")}
              </p>
              <fieldset className="min-w-0 space-y-3" disabled={!!stale || change.isPending || !data.editable}>
                {input("lesson")}
                {!!analysis.length && <div className="grid gap-3 sm:grid-cols-2">{[...analysis, "investigation"].map(input)}</div>}
                <h3 className="font-semibold">{t("reviewPrevention")}</h3>
                {data.suggestions.map(({ field, value }, i) => (
                  <p key={i}>{t("verifySuggestion", { field: t("fields." + field), value })}</p>
                ))}
                <div className="grid gap-3 sm:grid-cols-2">{prevention.map(input)}</div>
                {input("rationale")}
                {input("evidence")}
                <Button type="submit">{t("saveDraft")}</Button>
              </fieldset>
              <Button
                variant="secondary"
                onClick={() => {
                  setEditing(undefined)
                  close?.()
                  change.reset()
                }}
              >
                {t("cancel")}
              </Button>
            </form>
          )}
          {(change.isError || stale) && <p role="alert">{t("reviewFailed")}</p>}
          {!editing && (before || data.next_before) && (
            <div className="flex flex-wrap gap-2">
              {before && (
                <Button variant="secondary" onClick={() => setBefore(null)}>
                  {t("latest")}
                </Button>
              )}
              {data.next_before && (
                <Button variant="secondary" onClick={() => setBefore(data.next_before)}>
                  {t("olderVersions")}
                </Button>
              )}
            </div>
          )}
          {data.versions.map((version, index) => (
            <details key={version.id} open={index === 0}>
              <summary className="cursor-pointer font-semibold">
                {t(version.signed ? "signedReview" : "draft_review")} #{version.id} ·{" "}
                {t(actorLabel(version.actor, "agentAuthor"), { user: version.actor.user_id, run: version.actor.run_id })} ·{" "}
                {new Date(version.actor.created_at).toLocaleString()}
              </summary>
              <dl className="space-y-2 py-2">
                {Object.entries({ ...version.fields, rationale: version.rationale, evidence: version.evidence }).map(([name, value]) => (
                  <div key={name}>
                    <dt className="text-sm text-text-secondary">{t("fields." + name)}</dt>
                    <dd className="whitespace-pre-wrap [overflow-wrap:anywhere]">
                      {name === "evidence" ? (
                        <Evidence value={value} />
                      ) : name === "uncertainty" ? (
                        t(value === "known" ? "causeKnown" : "causeUnknown")
                      ) : name === "follow_up" && (value === "restricted" || version.fields.follow_up_id) ? (
                        t("prevention." + value)
                      ) : (
                        value
                      )}
                    </dd>
                  </div>
                ))}
              </dl>
            </details>
          ))}
        </div>
      </Card>
      {!close && <Prevention page={data} endpoint={base + "/work"} />}
    </>
  )
}
