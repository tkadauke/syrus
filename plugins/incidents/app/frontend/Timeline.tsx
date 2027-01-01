import { graphLink } from "./GraphHistory"
import { DetailTabs } from "./DetailTabs"
import { useState, useLayoutEffect, useRef, type FormEvent } from "react"
import { useLocation, useSearchParams } from "react-router-dom"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { getJson, postForm, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Skeleton } from "@app/components/Card"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { Markdown } from "@app/lib/Markdown"
import { useT } from "@app/hooks/useT"

import { FilePreview, useAttachment, type Attachment } from "./Media"

type Item = {
  media?: Attachment
  operation: string
  request_id?: number
  outcome?: string
  graph_id?: number
  graph_version?: number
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
  const graph = /^graph:([1-9]\d*):v([1-9]\d*)$/.exec(value)
  if (graph)
    return (
      <a className="text-brand hover:underline" href={path + graphLink(Number(graph[1]), Number(graph[2]))}>
        {value}
      </a>
    )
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
function useDraft() {
  const [time, setTime] = useState("")

  const [draft, setDraft] = useState<Draft>({ operation: "comment" })
  const [comment, setComment] = useState("")
  const attachment = useAttachment()
  function reset(next: Draft) {
    setTime("")
    attachment.reset()
    setComment("")
    setDraft(next)
  }
  return { draft, comment, setComment, attachment, reset, time, setTime }
}

export function useTimelineComposer() {
  const comments = useDraft()
  const timeline = useDraft()
  const media = useDraft()
  const pages = useRef<Record<string, Record<string, string>>>({ comments: { comments: "1" }, timeline: {} })
  return { comments, timeline, media, pages }
}

type TimelineProps = {
  reference: string
  merged?: boolean
  showReport?: () => void
  revealReview?: (id: number) => void
  composer: ReturnType<typeof useTimelineComposer>
}

export function Timeline({ reference, composer, revealReview, showReport, merged = false }: TimelineProps) {
  const { t, i18n } = useT("incidents")
  const { state } = useLocation()
  const [params, setParams] = useSearchParams()
  const panel = useRef<HTMLElement>(null)
  const editor = useRef<HTMLTextAreaElement>(null)
  const [posted, setPosted] = useState(0)
  const client = useQueryClient()
  const endpoint = "/api/v1/app/incidents/" + reference + "/timeline"
  const mediaEndpoint = "/api/v1/app/incidents/" + reference + "/media"
  const thread = params.get("entry")
  const comments = !thread && params.has("comments")
  const gallery = !thread && !comments && params.has("media")
  const digest = !thread && !comments && params.has("digest")
  const cursor = comments ? "comment_cursor" : "cursor"
  const query = new URLSearchParams()
  if (thread) query.set("entry_id", thread)
  if (comments) query.set("comments", "1")
  if (digest) query.set("digest", "1")
  if (params.has(cursor)) query.set("before", params.get(cursor)!)
  const url = (gallery ? mediaEndpoint : endpoint) + "?" + query
  useLayoutEffect(() => {
    const node = panel.current
    const grid = node?.parentElement
    if (!node || !grid) return
    let pane = grid.parentElement
    while (pane && !["auto", "scroll"].includes(getComputedStyle(pane).overflowY)) pane = pane.parentElement
    const resize = () => {
      if (getComputedStyle(node).position !== "sticky") {
        node.style.removeProperty("padding-top")
        return
      }
      // Measure from the grid, since the shell footer can push the sticky box
      // above the scrollport. Growing the box from that offset hides the tabs.
      const bounds = pane?.getBoundingClientRect()
      const top = bounds?.top ?? 0
      const height = (bounds?.bottom ?? window.innerHeight) - Math.max(top, grid.getBoundingClientRect().top)
      node.style.setProperty("--activity-height", Math.max(360, height) + "px")
      node.style.paddingTop = Math.max(0, top - node.getBoundingClientRect().top) + "px"
    }
    resize()
    const observer = typeof ResizeObserver === "undefined" ? null : new ResizeObserver(resize)
    observer?.observe(grid)
    if (pane) observer?.observe(pane)
    if (grid.previousElementSibling) observer?.observe(grid.previousElementSibling)
    const scrollTarget = pane ?? window
    window.addEventListener("resize", resize)
    scrollTarget.addEventListener("scroll", resize)
    return () => {
      observer?.disconnect()
      window.removeEventListener("resize", resize)
      scrollTarget.removeEventListener("scroll", resize)
    }
  }, [])
  const { data, isError } = useQuery({
    queryKey: ["incidents", "timeline", url],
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
  const discussion = comments || (!!thread && data?.items?.[0]?.operation === "comment")
  const {
    draft,
    comment,
    setComment,
    attachment,
    reset,
    time: occurred,
    setTime
  } = gallery ? composer.media : discussion ? composer.comments : composer.timeline
  function navigate(next: Record<string, string>, erasedGraph?: number) {
    const search = new URLSearchParams(params)
    for (const key of ["entry", "comments", "digest", "media", "cursor", "comment_cursor"]) search.delete(key)
    if (erasedGraph && Number(search.get("graph")) === erasedGraph) {
      search.delete("graph")
      search.delete("version")
    }
    if (merged) search.set("source", "1")
    for (const [key, value] of Object.entries(next)) search.set(key, value)
    setParams(search, { state, preventScrollReset: true })
  }
  function selectTab(key: string) {
    const current = discussion ? "comments" : "timeline"
    if (key === current) return
    // A linked entry belongs to the tab determined by its authorized root row.
    // Save only activity parameters so switching back cannot undo main-pane navigation.
    const page: Record<string, string> = {}
    for (const name of ["entry", "comments", "digest", "media", cursor]) {
      if (params.has(name)) page[name] = params.get(name)!
    }
    composer.pages.current[current] = page
    navigate(composer.pages.current[key])
  }
  const change = useMutation({
    gcTime: 0,
    mutationFn: (body: Draft & { upload?: FormData; body?: FormDataEntryValue; reason?: FormDataEntryValue | null; occurred_at?: string }) =>
      body.upload ? postForm(mediaEndpoint, body.upload) : postJson(endpoint, body),
    // The user can switch tabs before an upload finishes. Clear only its originating draft.
    onMutate: (body) => ({
      reset,
      url,
      erasedGraph: body.operation === "redact" ? data?.items.find((item) => item.entry_id === body.entry_id)?.graph_id : undefined
    }),
    onSuccess: async (_, variables, origin) => {
      if (variables.operation === "highlight" || variables.operation === "unhighlight") return
      if (variables.operation === "redact") {
        await client.cancelQueries({ queryKey: ["incidents", "timeline"] })
        client.removeQueries({ queryKey: ["incidents", "graphs"], type: "inactive" })
        await client.resetQueries({ queryKey: ["incidents", "graphs"], type: "active" })
        client.setQueriesData<Page>({ queryKey: ["incidents", "timeline"] }, (page) => page && { ...page, items: [] })
      }
      client.removeQueries({ queryKey: ["incidents", "timeline"], type: "inactive" })
      origin.reset({ operation: "comment" })
      if (origin.url !== url) return
      setPosted((n) => n + 1)
      navigate(gallery ? { media: "1" } : discussion ? { comments: "1" } : {}, origin.erasedGraph)
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["incidents"] })
  })
  const content = () => {
    if (isError)
      return (
        <div className="space-y-3 py-4">
          <p role="alert">{t("unavailable")}</p>
          <Button variant="secondary" onClick={() => navigate({})}>
            {t("allEntries")}
          </Button>
        </div>
      )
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
    function mention() {
      const input = editor.current
      if (!input) return
      const prefix = comment.slice(0, input.selectionStart)
      const token = prefix && !/\s$/.test(prefix) ? " @user-" : "@user-"
      const cursor = prefix.length + token.length
      setComment(prefix + token + comment.slice(input.selectionEnd))
      input.focus()
      requestAnimationFrame(() => input.setSelectionRange(cursor, cursor))
    }
    function compose(next: Draft) {
      change.reset()
      reset(next)
      if (next.operation === "edit") setComment(data?.items.find((row) => row.entry_id === next.entry_id)?.body ?? "")
      requestAnimationFrame(() => panel.current?.querySelector<HTMLElement>("form textarea,form select")?.focus())
    }
    const date = (value: string) => new Date(value).toLocaleString()
    const day = (value: string) => new Date(value).toLocaleDateString(i18n.language, { dateStyle: "long" })
    const clock = (value: string) => new Date(value).toLocaleTimeString(i18n.language, { timeStyle: "short" })
    return (
      <>
        {!discussion && (
          <div className="flex flex-wrap items-center justify-between gap-2 py-3">
            <Select
              aria-label={t("timeline")}
              fullWidth={false}
              className="max-w-full"
              value={gallery ? "media" : digest ? "digest" : thread ? "entry" : "allEntries"}
              onChange={(e) => navigate(e.target.value === "allEntries" ? {} : { [e.target.value]: "1" })}
            >
              {thread && (
                <option value="entry" disabled>
                  #{thread}
                </option>
              )}
              {["allEntries", "digest", "media"].map((key) => (
                <option key={key} value={key}>
                  {t(key)}
                </option>
              ))}
            </Select>
            <span className="text-xs text-text-secondary">{t("newest")}</span>
          </div>
        )}
        {thread && (
          <Button size="sm" variant="secondary" onClick={() => navigate({})}>
            {t("allEntries")}
          </Button>
        )}
        {params.has(cursor) && (
          <Button
            size="sm"
            variant="secondary"
            onClick={() => navigate(comments ? { comments: "1" } : digest ? { digest: "1" } : gallery ? { media: "1" } : thread ? { entry: thread } : {})}
          >
            {t("latest")}
          </Button>
        )}
        <div className="order-last lg:max-h-1/2 shrink-0 overflow-y-auto border-t border-border py-3">
          {change.isError && change.context?.url === url && (
            <p role="alert">
              {t(
                change.variables.operation === "highlight" || change.variables.operation === "unhighlight"
                  ? "highlightFailed"
                  : change.variables.upload
                    ? "uploadFailed"
                    : "responseFailed"
              )}
            </p>
          )}
          {!discussion && !gallery && draft.operation === "comment" && !draft.parent_id ? (
            data.responding && (
              <Button aria-label={t("event")} className="w-full" variant="secondary" onClick={() => compose({ operation: "event" })}>
                ＋ {t("event")}
              </Button>
            )
          ) : (
            <form
              {...(draft.operation === "comment" ? attachment.handlers : {})}
              className="min-w-0 space-y-2"
              key={posted + JSON.stringify(draft) + discussion + gallery}
              onSubmit={submit}
            >
              {stale ? (
                <p role="alert">{t("responseFailed")}</p>
              ) : (
                <>
                  {draft.parent_id && <p>{t("replyTo", { id: draft.parent_id })}</p>}
                  {draft.operation === "redact" && active ? (
                    <label className="block">
                      {active.graph_id ? t("graph.erase") : t("erase", { id: active.entry_id, time: date(active.occurred_at) })}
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
                      <span className="text-xs text-text-secondary">{t(gallery ? "caption" : "markdown")}</span>
                      <Textarea
                        ref={editor}
                        name="body"
                        rows={3}
                        required
                        value={comment}
                        placeholder={t(draft.operation === "event" ? "event" : "writeComment")}
                        onChange={(event) => setComment(event.target.value)}
                      />
                    </label>
                  )}

                  {draft.operation === "event" && (
                    <label className="block">
                      {t("occurred")}
                      <Input type="datetime-local" name="occurred_at" step="1" value={occurred} onChange={(event) => setTime(event.target.value)} />
                    </label>
                  )}
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    {draft.operation === "comment" && (
                      <div className="flex min-w-0 flex-wrap items-center gap-3">
                        {attachment.picker}
                        <button
                          type="button"
                          aria-label={t("mentionReader")}
                          title={t("markdown")}
                          className="rounded p-1 text-base text-brand hover:bg-surface-raised"
                          onClick={mention}
                        >
                          @
                        </button>
                      </div>
                    )}
                    <Button size="sm" type="submit" disabled={change.isPending || attachment.invalid || (gallery && !attachment.selected)}>
                      {t(gallery ? "attachFile" : draft.operation)}
                    </Button>
                  </div>
                </>
              )}
              {(draft.operation !== "comment" || draft.parent_id) && (
                <Button variant="secondary" className="ml-2" onClick={() => compose({ operation: "comment" })}>
                  {t("cancel")}
                </Button>
              )}
              <p className="text-xs text-text-secondary">{t("shareEvidence", { count: data.readers })}</p>
            </form>
          )}
        </div>
        <div key={url} className="min-h-0 flex-1 py-2 lg:overflow-y-auto lg:overscroll-contain">
          {discussion && !data.items.length && (
            <div className="mx-auto max-w-xs space-y-2 py-16 text-center">
              <h3 className="font-semibold">{t("emptyComments")}</h3>
              <p>{t("startDiscussion")}</p>
            </div>
          )}
          {!discussion && !data.items.length && <p>{t(gallery ? "noMedia" : "noEntries")}</p>}
          <ol className={gallery ? "grid min-w-0 grid-cols-1 gap-3" : "ml-3 border-l border-border pl-5"}>
            {data.items.map((item, index) => {
              const { entry_id, version } = item
              const firstOfDay = !gallery && (!index || day(data.items[index - 1].occurred_at) !== day(item.occurred_at))
              const action = item.operation === "event" ? t("eventLabel") : t(item.operation)
              const title =
                item.operation === "resolve" && item.outcome === "requested"
                  ? t("resolutionRequested")
                  : item.operation === "file" && item.outcome === "accepted"
                    ? t("filingAccepted")
                    : [action, item.outcome && t(item.outcome)].filter(Boolean).join(" · ")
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
                  className={`${gallery ? "rounded-lg border border-border px-3" : ""} relative min-w-0 scroll-mt-24 space-y-2 py-3 [overflow-wrap:anywhere] ${item.parent_id ? "ml-4 border-l border-border pl-3" : ""}`}
                >
                  {firstOfDay && <p className="-ml-8 bg-surface pb-2 text-xs font-semibold text-text-secondary">{day(item.occurred_at)}</p>}
                  <div className="flex flex-wrap items-center gap-2 text-sm">
                    {!gallery && (
                      <span aria-hidden="true" className="absolute -left-8 grid size-6 place-items-center rounded-full bg-surface-raised text-brand">
                        {item.request_id ? "◇" : "•"}
                      </span>
                    )}
                    <strong>{title}</strong>
                    {entry_id && link(entry_id)} {item.target_id && link(item.target_id)} {item.target}
                    {item.parent_id && <>↩ {link(item.parent_id)}</>}
                    {item.highlighted && <strong className="text-brand">{t("highlighted")}</strong>}
                    {item.suggested && <strong>{t("suggested")}</strong>}
                  </div>
                  <p className="text-xs text-text-secondary">
                    {actor} · <time dateTime={item.occurred_at}>{gallery ? date(item.occurred_at) : clock(item.occurred_at)}</time>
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
                  {item.graph_id && item.graph_version && <Evidence value={`graph:${item.graph_id}:v${item.graph_version}`} />}
                  {item.body === null && (
                    <em>
                      {item.graph_id && t("graph.heading") + " · "}
                      {t("redacted")}
                    </em>
                  )}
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
                  {item.operation === "file" && (
                    <button className="text-brand hover:underline" onClick={showReport}>
                      {t("intake")} ›
                    </button>
                  )}
                  {item.request_id && revealReview && (
                    <button className="text-brand hover:underline" onClick={() => revealReview(item.request_id!)}>
                      {t("reviewRequest")} ›
                    </button>
                  )}
                  {gallery && (
                    <a className="text-brand hover:underline" href={`?entry=${entry_id}#timeline`}>
                      {t("sourceEntry")}
                    </a>
                  )}
                  {!gallery && entry_id && (
                    <div className="flex flex-wrap gap-2 text-sm">
                      <Button size="sm" variant="secondary" onClick={() => compose({ operation: "comment", parent_id: entry_id })}>
                        {t("reply")}
                      </Button>
                      {item.editable && (
                        <Button size="sm" variant="secondary" disabled={change.isPending} onClick={() => compose({ operation: "edit", entry_id, version })}>
                          {t("edit")}
                        </Button>
                      )}
                      {data.responding && item.body && (
                        <Button
                          size="sm"
                          variant="secondary"
                          disabled={change.isPending || (draft.operation === "edit" && draft.entry_id === entry_id)}
                          onClick={() => change.mutate({ operation: item.highlighted ? "unhighlight" : "highlight", entry_id, version })}
                        >
                          {t(item.highlighted ? "unhighlight" : "highlight")}
                        </Button>
                      )}
                      {data.can_redact && item.body && (
                        <Button size="sm" variant="secondary" onClick={() => compose({ operation: "redact", entry_id, version })}>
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
            <Button variant="secondary" onClick={() => navigate({ ...Object.fromEntries(params), [cursor]: data.next_before! })}>
              {t("olderEntries")}
            </Button>
          )}
        </div>
      </>
    )
  }
  return (
    <aside
      ref={panel}
      id="timeline"
      tabIndex={-1}
      aria-label={t("activity")}
      className={[
        "flex min-w-0 scroll-mt-20 flex-col border-t border-border bg-surface px-4",
        "lg:sticky lg:top-0 lg:h-[var(--activity-height)] lg:border-l lg:border-t-0 lg:px-5"
      ].join(" ")}
    >
      <DetailTabs names={["comments", "timeline"]} active={discussion ? "comments" : "timeline"} label={t("activity")} select={selectTab}>
        {content()}
      </DetailTabs>
    </aside>
  )
}
