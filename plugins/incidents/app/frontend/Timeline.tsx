import { useState, type FormEvent } from "react"
import { useSearchParams } from "react-router-dom"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { Markdown } from "@app/lib/Markdown"
import { useT } from "@app/hooks/useT"

type Item = {
  operation: string
  outcome?: string
  entry_id?: number
  parent_id?: number
  target_id?: number
  target?: string
  version?: number
  body?: string | null
  previous_body?: string
  reason?: string
  highlighted?: boolean
  suggested?: boolean
  editable?: boolean
  fields?: Record<string, string>
  evidence?: string
  actor_kind: string
  user_id: number
  run_id?: number
  coworker_id?: number
  occurred_at: string
  recorded_at: string
  backdated?: boolean
}
type Page = { items: Item[]; next_before?: string; responding: boolean; can_redact: boolean; readers: number }
type Draft = { operation: string; entry_id?: number; version?: number; parent_id?: number }

export function Evidence({ value, path = "" }: { value: string; path?: string }) {
  const id = /^timeline:([1-9]\d*)$/.exec(value)?.[1]
  return id ? (
    <a className="text-brand hover:underline" href={`${path}?entry=${id}#timeline`}>
      {value}
    </a>
  ) : (
    <>{value}</>
  )
}

export function Timeline({ reference }: { reference: string }) {
  const { t } = useT("incidents")
  const [params, setParams] = useSearchParams()
  const [posted, setPosted] = useState(0)
  const [draft, setDraft] = useState<Draft>({ operation: "comment" })
  const client = useQueryClient()
  const endpoint = "/api/v1/app/incidents/" + reference + "/timeline"
  const thread = params.get("entry")
  const digest = params.has("digest")
  const query = new URLSearchParams()
  if (thread) query.set("entry_id", thread)
  if (digest) query.set("digest", "1")
  if (params.has("cursor")) query.set("before", params.get("cursor")!)
  const url = endpoint + "?" + query
  const { data, isError } = useQuery({
    queryKey: ["incidents", "timeline", url],
    queryFn: ({ signal }) => getJson<Page>(url, { signal }),
    retry: false,
    gcTime: 0,
    refetchInterval: 15000
  })
  function navigate(next: Record<string, string>) {
    setDraft({ operation: "comment" })
    setParams(next, { preventScrollReset: true })
    document.getElementById("timeline")?.scrollIntoView?.()
  }
  const change = useMutation({
    gcTime: 0,
    mutationFn: (body: Draft & { body?: FormDataEntryValue; reason?: FormDataEntryValue | null; occurred_at?: string }) => postJson(endpoint, body),
    onSuccess: async (_, variables) => {
      if (variables.operation === "highlight" || variables.operation === "unhighlight") return
      if (variables.operation === "redact") {
        await client.cancelQueries({ queryKey: ["incidents", "timeline"] })
        client.setQueriesData<Page>({ queryKey: ["incidents", "timeline"] }, (page) => page && { ...page, items: [] })
      }
      client.removeQueries({ queryKey: ["incidents", "timeline"], type: "inactive" })
      setPosted((n) => n + 1)
      navigate({})
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["incidents"] })
  })
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data?.items) return <Skeleton className="h-16" />
  const active = data.items.find((item) => item.entry_id && item.entry_id === draft.entry_id)
  const stale = draft.entry_id && (!active?.body || draft.version !== active.version)
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = new FormData(event.currentTarget)
    const time = form.get("occurred_at")
    const body = form.get("body")
    change.mutate({ ...draft, ...(body ? { body } : { reason: form.get("reason") }), ...(time ? { occurred_at: new Date(String(time)).toISOString() } : {}) })
  }
  function compose(next: Draft) {
    change.reset()
    setDraft(next)
    document.getElementById("timeline")?.scrollIntoView?.()
  }
  const date = (value: string) => new Date(value).toLocaleString()
  return (
    <section id="timeline" className="min-w-0 space-y-3 scroll-mt-16">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 className="font-semibold">{t("timeline")}</h2>
        <div className="flex flex-wrap gap-2">
          <Button variant="secondary" aria-pressed={!digest && !thread} onClick={() => navigate({})}>
            {t("allEntries")}
          </Button>
          <Button variant="secondary" aria-pressed={digest} onClick={() => navigate({ digest: "1" })}>
            {t("digest")}
          </Button>
        </div>
      </div>
      <Card>
        <form className="space-y-2" key={posted + JSON.stringify(draft)} onSubmit={submit}>
          <p className="text-sm text-text-secondary">{t("shareEvidence", { count: data.readers })}</p>
          {stale ? (
            <p role="alert">{t("responseFailed")}</p>
          ) : (
            <>
              {draft.parent_id && <p>{t("replyTo", { id: draft.parent_id })}</p>}
              {draft.operation === "redact" && active ? (
                <label className="block">
                  {t("erase", { id: active.entry_id, time: date(active.occurred_at) })}
                  <Select name="reason" required defaultValue="">
                    <option disabled value="">
                      {t("chooseReason")}
                    </option>
                    {["secret", "personal", "confidential"].map((key) => (
                      <option key={key} value={key}>
                        {t(key)}
                      </option>
                    ))}
                  </Select>
                </label>
              ) : (
                <label className="block">
                  {t("markdown")}
                  <Textarea name="body" rows={3} required defaultValue={active?.body ?? ""} />
                </label>
              )}
              {draft.operation === "event" && (
                <label className="block">
                  {t("occurred")}
                  <Input type="datetime-local" name="occurred_at" step="1" />
                </label>
              )}
              <Button type="submit" disabled={change.isPending}>
                {t(draft.operation)}
              </Button>
            </>
          )}
          {draft.operation === "comment" && !draft.parent_id ? (
            data.responding && (
              <Button variant="secondary" className="ml-2" onClick={() => compose({ operation: "event" })}>
                {t("event")}
              </Button>
            )
          ) : (
            <Button variant="secondary" className="ml-2" onClick={() => compose({ operation: "comment" })}>
              {t("cancel")}
            </Button>
          )}
          {change.isError && <p role="alert">{t("responseFailed")}</p>}
        </form>
      </Card>
      {!data.items.length && <p>{t("noEntries")}</p>}
      <ol className="divide-y divide-border">
        {data.items.map((item, index) => {
          const { entry_id, version } = item
          const actor = item.coworker_id
            ? t("coworker", { user: item.coworker_id })
            : t(item.run_id ? "agent" : item.actor_kind === "agent" ? "chatAgent" : "human", { user: item.user_id, run: item.run_id })
          const link = (id: number) => (
            <button className="font-medium text-brand hover:underline" onClick={() => navigate({ entry: String(id) })}>
              #{id}
            </button>
          )
          return (
            <li key={index} className={`min-w-0 space-y-2 py-3 [overflow-wrap:anywhere] ${item.parent_id ? "ml-4 border-l border-border pl-3" : ""}`}>
              <div className="flex flex-wrap items-center gap-2 text-sm">
                <strong>{actor}</strong>
                {t(item.operation)} {item.outcome && t(item.outcome)} {entry_id && link(entry_id)} {item.target_id && link(item.target_id)} {item.target}
                {item.parent_id && <>↩ {link(item.parent_id)}</>}
                {item.highlighted && <strong className="text-brand">{t("highlighted")}</strong>}
                {item.suggested && <strong>{t("suggested")}</strong>}
              </div>
              <p className="text-xs text-text-secondary">
                <time dateTime={item.occurred_at}>{date(item.occurred_at)}</time>
                {item.backdated && " · " + t("backdated", { time: date(item.recorded_at) })}
              </p>
              {item.previous_body && (
                <details>
                  <summary className="cursor-pointer">{t("previousBody")}</summary>
                  <Markdown text={item.previous_body} linkifySlugs={false} highlightCode={false} />
                </details>
              )}
              {item.body && <Markdown text={item.body} linkifySlugs={false} highlightCode={false} />}
              {item.body === null && <em>{t("redacted")}</em>}
              {item.reason && <p>{item.operation === "redact" ? t(item.reason) : item.reason}</p>}
              {Object.entries(item.fields ?? {}).map(([key, value]) => (
                <p key={key}>
                  <strong>{t("fields." + key)}</strong> {value}
                </p>
              ))}
              {item.evidence && (
                <p>
                  {t("fields.evidence")} · <Evidence value={item.evidence} />
                </p>
              )}
              {entry_id && (
                <div className="flex flex-wrap gap-2 text-sm">
                  <Button variant="secondary" onClick={() => compose({ operation: "comment", parent_id: entry_id })}>
                    {t("reply")}
                  </Button>
                  {item.editable && (
                    <Button variant="secondary" disabled={change.isPending} onClick={() => compose({ operation: "edit", entry_id, version })}>
                      {t("edit")}
                    </Button>
                  )}
                  {data.responding && item.body && (
                    <Button
                      variant="secondary"
                      disabled={change.isPending || (draft.operation === "edit" && draft.entry_id === entry_id)}
                      onClick={() => change.mutate({ operation: item.highlighted ? "unhighlight" : "highlight", entry_id, version })}
                    >
                      {t(item.highlighted ? "unhighlight" : "highlight")}
                    </Button>
                  )}
                  {data.can_redact && item.body && (
                    <Button variant="secondary" onClick={() => compose({ operation: "redact", entry_id, version })}>
                      {t("redact")}
                    </Button>
                  )}
                </div>
              )}
            </li>
          )
        })}
      </ol>
      {data.next_before && (
        <Button variant="secondary" onClick={() => navigate({ ...Object.fromEntries(params), cursor: data.next_before! })}>
          {t("olderEntries")}
        </Button>
      )}
    </section>
  )
}
