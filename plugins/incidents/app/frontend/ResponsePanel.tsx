import { Evidence } from "./Timeline"
import { useState, type FormEvent } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Modal } from "@app/components/Modal"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import { localTime } from "./Filing"

export type LiveResponse = {
  state: string
  peak_level: string
  fields: Record<string, string>
  intervals: { started_at?: string; detected_at?: string; mitigated_at?: string; impact_ended_at?: string }[]
  revision: string
  version: number
  responding: boolean
  readers: number
  lead_user_id?: number
  lead_coworker_id?: number
}
type RecordInfo = {
  matches?: { display_id: string; title: string; web_path: string }[]
  display_id: string
  level: string
  planned: boolean
  impact: string | null
}

const summary = ["summary", "hypotheses", "next_action", "next_update"]
const forms: Record<string, string[]> = {
  merge: ["canonical"],
  update: summary,
  activate: [],
  mitigate: ["intervention", "impact", "mitigated_at"],
  reactivate: ["intervention", "impact"],
  resolve: ["impact_ended_at", "verification", "risks"],
  reopen: ["impact", "started_at", "detected_at"],
  complete: ["outcome", "verification"]
}
const actions: Record<string, string[]> = {
  scheduled: ["update", "activate"],
  active: ["update", "mitigate", "resolve"],
  mitigated: ["update", "reactivate", "resolve"],
  resolved: ["reopen"],
  reviewed: ["reopen"]
}
const times = ["next_update", "impact_ended_at", "started_at", "mitigated_at", "detected_at"]

export function ResponsePanel({
  record,
  live,
  onMergeRequested,
  mode,
  close
}: {
  mode?: "propose" | "resolve"
  close?: () => void
  record: RecordInfo
  live: LiveResponse
  onMergeRequested: (id: number) => void
}) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const [draft, setDraft] = useState<{ operation: string; revision: string; key: string } | undefined>(() =>
    mode === "resolve" ? { operation: "resolve", revision: live.revision, key: crypto.randomUUID() } : undefined
  )
  const operations = [...(record.planned && live.state === "active" ? ["update", "complete"] : (actions[live.state] ?? [])), "merge"]
  const operation = draft?.operation ?? ""
  const fields = operation === "update" && !record.planned ? [...summary, "impact", "level"] : (forms[operation] ?? [])
  const approval = ["resolve", "reopen", "complete", "merge"].includes(operation)
  const change = useMutation({
    mutationFn: (body: object) => postJson<{ request_id: number }>("/api/v1/app/incidents/" + record.display_id + "/response", body),
    onSuccess: ({ request_id }) => {
      setDraft(undefined)
      close?.()
      if (operation === "merge") onMergeRequested(request_id)
    },
    onSettled: () => Promise.all(["incidents", "incidentDecisions"].map((key) => client.invalidateQueries({ queryKey: [key] })))
  })
  const defaults: Record<string, string> = { ...live.fields, impact: record.impact ?? "", level: record.level }
  function inputValue(name: string) {
    if (operation !== "update" || !fields.includes(name)) return ""
    const value = defaults[name] ?? ""
    return times.includes(name) ? localTime(value).replace(/:00$/, "") : value.replace(/\r\n?/g, "\n")
  }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!draft || draft.revision !== live.revision) return
    const data = new FormData(event.currentTarget)
    const proposal: Record<string, string> = {}
    for (const name of fields) {
      const raw = String(data.get(name) ?? "")
      if (operation === "update" && raw === inputValue(name)) continue
      const value = raw.trim()
      if (!value && times.includes(name) && operation !== "update") continue
      proposal[name] = times.includes(name) && value ? new Date(value).toISOString() : value
    }
    change.mutate({
      operation,
      proposal,
      revision: draft.revision,
      idempotency_key: draft.key,
      evidence: data.get("evidence"),
      rationale: data.get("rationale")
    })
  }
  function start(action: string) {
    change.reset()
    setDraft({ operation: action, revision: live.revision, key: crypto.randomUUID() })
  }
  return (
    <>
      {mode === "propose" && live.responding && (
        <div className="grid gap-3">
          {operations
            .filter((key) => ["resolve", "complete", "reopen", "merge"].includes(key))
            .map((key) => (
              <Button key={key} onClick={() => start(key)}>
                {t(key)}
              </Button>
            ))}
        </div>
      )}
      {!mode && live.responding && (
        <div className="relative flex items-center gap-2">
          {operations.includes("update") && (
            <Button aria-label={t("update")} onClick={() => start("update")}>
              <svg aria-hidden="true" className="size-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
                <path d="M4 16 17 3l4 4-13 13-5 1zM14 6l4 4" />
              </svg>
              <span className="hidden sm:inline">{t("update")}</span>
            </Button>
          )}
          <details>
            <summary aria-label={t("actions")} className="cursor-pointer list-none p-2">
              •••
            </summary>
            <div className="absolute right-0 z-10 grid w-max max-w-[80vw] rounded border border-border bg-surface p-2 shadow-lg">
              {operations
                .filter((action) => action !== "update")
                .map((action) => (
                  <button
                    key={action}
                    className="rounded p-2 text-left hover:bg-surface-raised"
                    onClick={(e) => {
                      e.currentTarget.closest("details")!.open = false
                      start(action)
                    }}
                  >
                    {t(action)}
                  </button>
                ))}
            </div>
          </details>
        </div>
      )}
      <Modal
        open={!!draft}
        label={t(operation || "actions")}
        onClose={() => {
          if (!change.isPending) {
            setDraft(undefined)
            if (mode === "resolve") close?.()
          }
        }}
        className="max-h-[90dvh] w-full max-w-xl overflow-y-auto rounded bg-surface p-5 [overflow-wrap:anywhere]"
      >
        {draft && (
          <form onSubmit={submit} className="space-y-3">
            <h3 className="font-semibold">{t(operation)}</h3>
            {operation === "merge" && (
              <div className="space-y-1 text-sm">
                <p>{t("mergeHelp")}</p>
                <datalist id="merge-matches">
                  {record.matches?.map((row) => (
                    <option key={row.display_id} value={row.display_id}>
                      {row.title}
                    </option>
                  ))}
                </datalist>
                {!!record.matches?.length && <h4 className="font-semibold">{t("matches")}</h4>}
                {record.matches?.map((row) => (
                  <a key={row.display_id} href={row.web_path} className="block text-brand hover:underline" target="_blank" rel="noreferrer">
                    {row.display_id} · {row.title}
                  </a>
                ))}
              </div>
            )}
            <p className="text-sm">{t("shareEvidence", { count: live.readers })}</p>
            {fields.some((name) => times.includes(name)) && <p className="text-sm">{t("responseTimes")}</p>}
            <fieldset disabled={change.isPending || draft.revision !== live.revision || !live.responding} className="min-w-0 space-y-2">
              {[...fields, "rationale", "evidence"].map((name) => {
                const value = inputValue(name)
                return (
                  <label className="block" key={name}>
                    {t("fields." + name)}
                    {name === "canonical" ? (
                      <Input required name={name} list="merge-matches" />
                    ) : name === "level" ? (
                      <Select name={name} defaultValue={value}>
                        {["L1", "L2", "L3"].map((level) => (
                          <option key={level} value={level}>
                            {level} · {t(level)}
                          </option>
                        ))}
                      </Select>
                    ) : times.includes(name) ? (
                      <Input name={name} type="datetime-local" step="1" required={name === "impact_ended_at"} defaultValue={value} />
                    ) : (
                      <Textarea
                        name={name}
                        placeholder={name === "evidence" ? t("cite") : undefined}
                        rows={2}
                        required={!summary.includes(name)}
                        defaultValue={value}
                      />
                    )}
                  </label>
                )
              })}
              <Button type="submit">{t(approval ? "request" : "saveResponse")}</Button>
            </fieldset>
            <Button
              variant="secondary"
              disabled={change.isPending}
              onClick={() => {
                setDraft(undefined)
                if (mode === "resolve") close?.()
              }}
            >
              {t("cancel")}
            </Button>
            {(change.isError || draft.revision !== live.revision || !live.responding) && <p role="alert">{t("responseFailed")}</p>}
          </form>
        )}
      </Modal>
    </>
  )
}

export function ResponseSummary({ live }: { live: LiveResponse }) {
  const { t } = useT("incidents")
  const fields = [...summary, "evidence", "intervention", "outcome", "verification", "risks"].filter((key) => live.fields[key])
  return (
    <div className="space-y-3">
      <h3 className="font-semibold">{t("responseVersion", { version: live.version })}</h3>
      {!fields.length && <p>{t("noResponse")}</p>}
      <dl className="space-y-4">
        {fields.map((key) => (
          <div key={key}>
            <dt className="mb-1 font-semibold">{t("fields." + key)}</dt>
            <dd className="whitespace-pre-wrap">
              {key === "next_update" ? (
                Number.isFinite(Date.parse(live.fields[key])) ? (
                  new Date(live.fields[key]).toLocaleString()
                ) : (
                  t("unknownTime")
                )
              ) : key === "evidence" ? (
                <Evidence value={live.fields[key]} />
              ) : (
                live.fields[key]
              )}
            </dd>
          </div>
        ))}
      </dl>
    </div>
  )
}
