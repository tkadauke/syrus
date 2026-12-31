import { Review } from "./Review"
import { Work } from "./Work"
import { useState, type FormEvent } from "react"
import { useLocation, useSearchParams } from "react-router-dom"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { getJson, postForm, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { Markdown } from "@app/lib/Markdown"
import { useT } from "@app/hooks/useT"

import { FilePreview, useAttachment, type Attachment } from "./Media"

type Item = {
  media?: Attachment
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

type GalleryPage = {
  items: (Attachment & Pick<Item, "entry_id" | "actor_kind" | "user_id" | "run_id" | "coworker_id" | "recorded_at"> & { caption: string })[]
  next_before?: number
  readers: number
}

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

// The browser can resolve the fragment before the target arrives. A stable
// ref scrolls when the source mounts without moving readers on each poll.
export function scrollToAnchor(target: HTMLElement | null) {
  target?.scrollIntoView?.({ block: "start" })
}

// The detail page can temporarily hide the whole timeline while offline.
// Keep the pending upload and its reply target together across that remount.
export function useTimelineComposer() {
  const [draft, setDraft] = useState<Draft>({ operation: "comment" })
  const [comment, setComment] = useState("")
  const attachment = useAttachment()
  function reset(next: Draft) {
    attachment.reset()
    setComment("")
    setDraft(next)
  }
  return { draft, comment, setComment, attachment, reset }
}

type TimelineProps = {
  reference: string
  planned?: boolean
  merged?: boolean
  revealReview?: (id: number) => void
  composer: ReturnType<typeof useTimelineComposer>
}

export function Timeline({ reference, composer, revealReview, planned = false, merged = false }: TimelineProps) {
  const { t } = useT("incidents")
  const { hash } = useLocation()
  const [params, setParams] = useSearchParams()
  const [posted, setPosted] = useState(0)
  const { draft, comment, setComment, attachment, reset } = composer
  const client = useQueryClient()
  const endpoint = "/api/v1/app/incidents/" + reference + "/timeline"
  const mediaEndpoint = "/api/v1/app/incidents/" + reference + "/media"
  const review = params.has("review")
  const work = params.has("work")
  const gallery = params.has("media")
  const thread = params.get("entry")
  const digest = params.has("digest")
  const query = new URLSearchParams()
  if (thread) query.set("entry_id", thread)
  if (digest) query.set("digest", "1")
  if (params.has("cursor")) query.set("before", params.get("cursor")!)
  const url = (gallery ? mediaEndpoint : endpoint) + "?" + query
  const { data, isError } = useQuery({
    queryKey: ["incidents", "timeline", url],
    enabled: !work && !review,
    queryFn: async ({ signal }): Promise<Page> => {
      if (!gallery) return getJson<Page>(url, { signal })
      const result = await getJson<GalleryPage>(url, { signal })
      return {
        readers: result.readers,
        responding: false,
        can_redact: false,
        next_before: result.next_before?.toString(),
        items: result.items.map((file) => ({ ...file, operation: "media", media: file, body: file.caption, occurred_at: file.recorded_at }))
      }
    },
    retry: false,
    gcTime: 0,
    refetchInterval: 15000
  })
  function navigate(next: Record<string, string>) {
    reset({ operation: "comment" })
    setParams(merged || params.has("source") ? { ...next, source: "1" } : next, { preventScrollReset: true })
    document.getElementById("timeline")?.scrollIntoView?.()
  }
  const change = useMutation({
    gcTime: 0,
    mutationFn: (body: Draft & { upload?: FormData; body?: FormDataEntryValue; reason?: FormDataEntryValue | null; occurred_at?: string }) =>
      body.upload ? postForm(mediaEndpoint, body.upload) : postJson(endpoint, body),
    onSuccess: async (_, variables) => {
      if (variables.operation === "highlight" || variables.operation === "unhighlight") return
      if (variables.operation === "redact") {
        await client.cancelQueries({ queryKey: ["incidents", "timeline"] })
        client.setQueriesData<Page>({ queryKey: ["incidents", "timeline"] }, (page) => page && { ...page, items: [] })
      }
      client.removeQueries({ queryKey: ["incidents", "timeline"], type: "inactive" })
      setPosted((n) => n + 1)
      navigate(gallery ? { media: "1" } : {})
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["incidents"] })
  })
  const navigation = (
    <div className="flex flex-wrap items-center justify-between gap-2">
      <h2 className="font-semibold">{t(review ? "fields.review" : work ? "work" : gallery ? "media" : "timeline")}</h2>
      <div className="flex flex-wrap gap-2">
        <Button variant="secondary" aria-pressed={!review && !work && !gallery && !digest && !thread} onClick={() => navigate({})}>
          {t("allEntries")}
        </Button>
        <Button variant="secondary" aria-pressed={digest} onClick={() => navigate({ digest: "1" })}>
          {t("digest")}
        </Button>
        <Button variant="secondary" aria-pressed={gallery} onClick={() => navigate({ media: "1" })}>
          {t("media")}
        </Button>
        <Button variant="secondary" aria-pressed={work} onClick={() => navigate({ work: "1" })}>
          {t("work")}
        </Button>
        <Button variant="secondary" aria-pressed={review} onClick={() => navigate({ review: "1" })}>
          {t("fields.review")}
        </Button>
      </div>
    </div>
  )
  const from = params.get("from")
  const ref = params.get("ref")
  const source = (from === "job" || from === "failure") && ref ? { from, ref } : undefined
  if (review || work)
    return (
      <section ref={hash === "#timeline" ? scrollToAnchor : undefined} id="timeline" className="min-w-0 space-y-3 scroll-mt-16">
        {navigation}
        {review ? (
          <Review reveal={revealReview} key={reference} reference={reference} />
        ) : (
          <Work key={reference + from + ref} reference={reference} planned={planned} source={source} />
        )}
      </section>
    )
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data?.items) return <Skeleton className="h-16" />
  const active = data.items.find((item) => item.entry_id && item.entry_id === draft.entry_id)
  const stale = draft.entry_id && (!active?.body || draft.version !== active.version)
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = new FormData(event.currentTarget)
    const time = form.get("occurred_at")
    const body = form.get("body")
    const upload = draft.operation === "comment" ? attachment.form(String(body), draft.parent_id) : undefined
    if (gallery && !upload) return
    change.mutate({
      ...draft,
      upload,
      ...(body ? { body } : { reason: form.get("reason") }),
      ...(time ? { occurred_at: new Date(String(time)).toISOString() } : {})
    })
  }
  function compose(next: Draft) {
    change.reset()
    reset(next)
    document.getElementById("timeline")?.scrollIntoView?.()
  }
  const date = (value: string) => new Date(value).toLocaleString()
  return (
    <section id="timeline" className="min-w-0 space-y-3 scroll-mt-16">
      {navigation}
      <Card>
        <form
          {...(draft.operation === "comment" ? attachment.handlers : {})}
          className="min-w-0 space-y-2"
          key={posted + JSON.stringify(draft)}
          onSubmit={submit}
        >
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
                  {t(gallery ? "caption" : "markdown")}
                  {draft.operation === "comment" ? (
                    <Textarea name="body" rows={3} required value={comment} onChange={(event) => setComment(event.target.value)} />
                  ) : (
                    <Textarea name="body" rows={3} required defaultValue={active?.body ?? ""} />
                  )}
                </label>
              )}
              {draft.operation === "comment" && attachment.picker}
              {draft.operation === "event" && (
                <label className="block">
                  {t("occurred")}
                  <Input type="datetime-local" name="occurred_at" step="1" />
                </label>
              )}
              <Button type="submit" disabled={change.isPending || attachment.invalid || (gallery && !attachment.selected)}>
                {t(gallery ? "attachFile" : draft.operation)}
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
          {change.isError && <p role="alert">{t(attachment.selected ? "uploadFailed" : "responseFailed")}</p>}
        </form>
      </Card>
      {!data.items.length && <p>{t(gallery ? "noMedia" : "noEntries")}</p>}
      <ol className={gallery ? "grid min-w-0 grid-cols-1 gap-3 sm:grid-cols-2" : "divide-y divide-border"}>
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
            <li
              ref={!gallery && entry_id && String(entry_id) === thread ? scrollToAnchor : undefined}
              key={item.media ? "file-" + item.media.id : index}
              className={`${gallery ? "rounded-lg border border-border px-3" : ""} min-w-0 scroll-mt-16 space-y-2 py-3 [overflow-wrap:anywhere] ${item.parent_id ? "ml-4 border-l border-border pl-3" : ""}`}
            >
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
              {item.media && <FilePreview file={item.media} endpoint={mediaEndpoint} />}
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
              {gallery && (
                <a className="text-brand hover:underline" href={`?entry=${entry_id}#timeline`}>
                  {t("sourceEntry")}
                </a>
              )}
              {!gallery && entry_id && (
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
