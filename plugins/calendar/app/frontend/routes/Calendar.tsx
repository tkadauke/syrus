import { useActionPublisher } from "@app/pluginSdk"
import { CalendarDialog } from "./CalendarDialog"
import { dayKey, useCalendarActions, type CalendarOperation } from "./calendarActions"
import { useQuery } from "@tanstack/react-query"
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { FilterBar, topFilterChildren, type FilterChip, type FilterSchemaField, type FilterTree } from "@app/components/FilterBar"
import { Avatar } from "@app/components/Avatar"
import { Modal } from "@app/components/Modal"
import { Button, Notice, Page, PageHeading, Section, Text } from "@app/components/ui"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useT } from "@app/hooks/useT"
import { fetchCalendar, type CalendarEvent } from "../api/calendar"
import {
  addCalendarDays,
  DAY_HEIGHT,
  HOUR_HEIGHT,
  positionEvents,
  resolveDuration,
  validCalendarRange,
  zonedParts,
  type DurationResolution
} from "./calendarLayout"

const EVENT_DETAILS_MODAL_CLASS = [
  "max-h-[calc(100dvh-2rem)] w-full max-w-lg overflow-y-auto",
  "rounded-[var(--radius-panel)] bg-surface p-5 shadow-[var(--shadow-panel)]"
].join(" ")
const OCCURRENCES_PER_PAGE = 200

export default function CalendarRoute() {
  const { t, i18n } = useT("calendar")
  const location = useLocation()
  usePageTitle(t("title"))
  const [anchor, setAnchor] = useState(() => startOfWeek(new Date()))
  const [selected, setSelected] = useState(() => new Date())
  const [days, setDays] = useState(7)
  const [blockedRange, setBlockedRange] = useState(false)
  const [dialog, setDialog] = useState<Exclude<CalendarOperation, "today"> | null>(() => {
    const value = new URLSearchParams(location.search).get("action")
    return value === "date" || value === "range" || value === "source" ? value : null
  })
  const [view, setView] = useState<"week" | "agenda">("week")
  const timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone
  const end = useMemo(() => addCalendarDays(anchor, days), [anchor, days])
  const query = useQuery({ queryKey: ["calendar", anchor.toISOString(), end.toISOString()], queryFn: () => fetchCalendar(anchor, end) })
  function applyDate(date: Date, span?: number) {
    setBlockedRange(false)
    setSelected(date)
    setDays(span ?? 7)
    setAnchor(span ? date : startOfWeek(date))
    if (span) setView("agenda")
  }
  function shift(direction: number) {
    const next = addCalendarDays(anchor, direction * days)
    if (!validCalendarRange(next, addCalendarDays(next, days))) {
      setBlockedRange(true)
      return
    }
    setBlockedRange(false)
    setAnchor(next)
    setSelected(addCalendarDays(selected, direction * days))
  }
  useCalendarActions(selected, anchor, end, query.dataUpdatedAt, (operation) => {
    if (operation === "today") applyDate(new Date())
    else setDialog(operation)
  })
  const filterTree = decodeFilter(location.search)
  const sources = Array.from(new Set((query.data?.events ?? []).map((event) => event.source_id)))
  const categories = Array.from(new Set((query.data?.events ?? []).map((event) => event.kind)))
  const events = (query.data?.events ?? []).filter((event) => matchesFilters(event, filterTree))
  const cadenceBands = events.filter((event) => event.cadence?.band)
  const occurrences = events.filter((event) => !event.cadence?.band)
  const filterSchema: FilterSchemaField[] = [
    { field: "source", label: t("source_filter"), bucket: "calendar", operators: ["is", "is_not"], values: sources },
    { field: "category", label: t("category_filter"), bucket: "calendar", operators: ["is", "is_not"], values: categories }
  ]
  const formatter = new Intl.DateTimeFormat(i18n.language, { weekday: "short", month: "short", day: "numeric", hour: "2-digit", minute: "2-digit", timeZone })

  return (
    <Page.Root aria-label={t("title")} gutter="responsive" size="wide">
      <Page.Header className="border-b border-border pb-4">
        <Page.HeadingGroup>
          <PageHeading>{t("title")}</PageHeading>
          <Page.Description>{t("description")}</Page.Description>
        </Page.HeadingGroup>
      </Page.Header>
      <div className="flex flex-wrap items-center gap-2 py-3" aria-label={t("controls")}>
        <button className="rounded border border-border px-3 py-1.5" onClick={() => shift(-1)}>
          {days === 7 ? t("previous") : t("actions.previous")}
        </button>
        <button className="rounded border border-border px-3 py-1.5" onClick={() => applyDate(new Date())}>
          {t("today")}
        </button>
        <button className="rounded border border-border px-3 py-1.5" onClick={() => shift(1)}>
          {days === 7 ? t("next") : t("actions.next")}
        </button>
        <FilterBar className="min-w-64 flex-1" filter={filterTree} filterSchema={filterSchema} pathname={location.pathname} search={location.search} />
        <div className="ml-auto inline-flex rounded border border-border" role="group" aria-label={t("view_filter")}>
          {(["week", "agenda"] as const).map((value) => (
            <button
              aria-pressed={view === value}
              className="px-3 py-1.5"
              key={value}
              onClick={() => {
                if (value === "week") applyDate(selected)
                setView(value)
              }}
            >
              {t(value)}
            </button>
          ))}
        </div>
        <Text variant="caption" tone="muted" className="w-full text-right">
          {dayKey(anchor)} – {dayKey(addCalendarDays(end, -1))} · {t("timezone", { zone: timeZone })}
        </Text>
      </div>
      {blockedRange ? <Notice tone="warning">{t("actions.shorterRange")}</Notice> : null}
      {dialog ? (
        <CalendarDialog
          operation={dialog}
          close={() => setDialog(null)}
          selected={selected}
          start={anchor}
          end={end}
          sources={sources}
          filter={filterTree}
          apply={applyDate}
        />
      ) : null}
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("error")}</Notice> : null}
      {query.data?.failures.length ? <Notice tone="warning">{t("partial")}</Notice> : null}
      {query.data && events.length === 0 ? <Notice>{t("empty")}</Notice> : null}
      <CadenceSummary events={cadenceBands} formatter={formatter} />
      {view === "week" ? (
        <Week selected={selected} events={occurrences} anchor={anchor} formatter={formatter} timeZone={timeZone} />
      ) : (
        <Agenda events={occurrences} formatter={formatter} />
      )}
    </Page.Root>
  )
}

function Week({
  selected,
  events,
  anchor,
  formatter,
  timeZone
}: {
  selected: Date
  events: CalendarEvent[]
  anchor: Date
  formatter: Intl.DateTimeFormat
  timeZone: string
}) {
  const page = useOccurrencePage(events)
  const positioned = positionEvents(page.events, timeZone)
  const selectedKey = dayKey(selected)
  const grid = useRef<HTMLDivElement>(null)
  const corner = useRef<HTMLDivElement>(null)
  const currentDay = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    if (!grid.current || !corner.current || !currentDay.current) return
    const day = currentDay.current.getBoundingClientRect()
    const left = corner.current.getBoundingClientRect().right
    const right = grid.current.getBoundingClientRect().left + grid.current.clientLeft + grid.current.clientWidth
    if (day.left < left) grid.current.scrollLeft += Math.floor(day.left - left)
    else if (day.right > right) grid.current.scrollLeft += Math.ceil(day.right - right)
  }, [selected])
  return (
    <div className="space-y-3">
      <OccurrencePagination {...page} />
      <div ref={grid} className="max-h-[75vh] overflow-auto rounded border border-border" data-testid="week-time-grid">
        <div className="grid min-w-[76rem] grid-cols-[4rem_repeat(7,minmax(10rem,1fr))]">
          <div ref={corner} className="sticky left-0 top-0 z-30 border-b border-r border-border bg-surface" />
          {Array.from({ length: 7 }, (_, day) => {
            const date = addCalendarDays(anchor, day)
            const current = dayKey(date) === selectedKey
            return (
              <div
                ref={current ? currentDay : undefined}
                aria-current={current ? "date" : undefined}
                className="sticky top-0 z-20 border-b border-r border-border bg-surface px-2 py-2 font-semibold aria-[current=date]:text-brand"
                key={date.toISOString()}
              >
                {formatter.format(date).split(",").slice(0, 2).join(",")}
              </div>
            )
          })}
          <div className="sticky left-0 z-20 border-r border-border bg-surface" style={{ height: DAY_HEIGHT }}>
            {Array.from({ length: 24 }, (_, hour) => (
              <div className="relative border-t border-border px-1 text-right text-xs text-muted" key={hour} style={{ height: HOUR_HEIGHT }}>
                <span className="relative -top-2.5 bg-surface px-1">{String(hour).padStart(2, "0")}:00</span>
              </div>
            ))}
          </div>
          {Array.from({ length: 7 }, (_, day) => {
            const date = addCalendarDays(anchor, day)
            const dayKey = zonedParts(date, timeZone).dayKey
            const daily = positioned.filter((item) => item.dayKey === dayKey)
            return (
              <div className="relative border-r border-border" data-calendar-day={dayKey} key={dayKey} style={{ height: DAY_HEIGHT }}>
                {Array.from({ length: 24 }, (_, hour) => (
                  <div className="absolute inset-x-0 border-t border-border" key={hour} style={{ top: hour * HOUR_HEIGHT }} />
                ))}
                {daily.map((item) => (
                  <div
                    className="absolute z-10 px-0.5 focus-within:z-30"
                    data-calendar-event={item.event.id}
                    key={`${item.event.source_id}-${item.event.id}`}
                    style={{
                      top: item.top,
                      height: item.height,
                      left: `${(item.lane / item.laneCount) * 100}%`,
                      width: `${100 / item.laneCount}%`
                    }}
                  >
                    <EventCard event={item.event} formatter={formatter} compact durationResolution={item.duration} />
                  </div>
                ))}
              </div>
            )
          })}
        </div>
      </div>
    </div>
  )
}

function Agenda({ events, formatter }: { events: CalendarEvent[]; formatter: Intl.DateTimeFormat }) {
  const page = useOccurrencePage(events)
  return (
    <div className="space-y-2">
      <OccurrencePagination {...page} />
      {page.events.map((event) => (
        <EventCard event={event} formatter={formatter} key={`${event.source_id}-${event.id}`} />
      ))}
    </div>
  )
}

function CadenceSummary({ events, formatter }: { events: CalendarEvent[]; formatter: Intl.DateTimeFormat }) {
  const { t } = useT("calendar")
  const [open, setOpen] = useState(false)
  if (!events.length) return null

  return (
    <>
      <Section.Root className="mb-3 min-w-0" aria-label={t("cadence_bands")}>
        <button aria-expanded={open} className="flex w-full min-w-0 items-center gap-2 px-3 py-2 text-left" onClick={() => setOpen(true)} type="button">
          <Text className="shrink-0 font-medium">{t("cadence_summary", { count: events.length })}</Text>
          {/* A visual preview only: as part of the button's name it read every
              cadence title aloud, the flood this summary exists to prevent.
              The titles are in the dialog the button opens. */}
          <Text aria-hidden="true" className="min-w-0 flex-1 truncate" variant="caption" tone="muted">
            {events.map((event) => event.title).join(" · ")}
          </Text>
          <Text className="shrink-0 text-brand" variant="caption">
            {t("view_cadences")}
          </Text>
        </button>
      </Section.Root>
      <Modal className={EVENT_DETAILS_MODAL_CLASS} label={t("cadence_bands")} onClose={() => setOpen(false)} open={open}>
        <div className="mb-3 flex items-center justify-between gap-3 border-b border-border pb-3">
          <Text variant="heading-md">{t("cadence_bands")}</Text>
          <Button onClick={() => setOpen(false)} size="sm" variant="secondary">
            {t("close_cadences")}
          </Button>
        </div>
        <div className="space-y-2">
          {events.map((event) => (
            <EventCard event={event} formatter={formatter} key={`${event.source_id}-${event.id}`} />
          ))}
        </div>
      </Modal>
    </>
  )
}

type OccurrencePage = ReturnType<typeof useOccurrencePage>

function useOccurrencePage(events: CalendarEvent[]) {
  const [pageIndex, setPageIndex] = useState(0)
  const pageCount = Math.max(1, Math.ceil(events.length / OCCURRENCES_PER_PAGE))
  const eventSetKey = `${events[0]?.source_id ?? ""}:${events[0]?.id ?? ""}:${events.at(-1)?.source_id ?? ""}:${events.at(-1)?.id ?? ""}:${events.length}`
  useEffect(() => setPageIndex(0), [eventSetKey])
  return {
    events: events.slice(pageIndex * OCCURRENCES_PER_PAGE, (pageIndex + 1) * OCCURRENCES_PER_PAGE),
    pageIndex,
    pageCount,
    total: events.length,
    setPageIndex
  }
}

function OccurrencePagination({ pageIndex, pageCount, total, setPageIndex }: Omit<OccurrencePage, "events">) {
  const { t } = useT("calendar")
  if (pageCount === 1) return null
  const first = pageIndex * OCCURRENCES_PER_PAGE + 1
  const last = Math.min(total, (pageIndex + 1) * OCCURRENCES_PER_PAGE)
  return (
    <nav className="flex min-w-0 items-center justify-between gap-2 text-sm" aria-label={t("occurrence_pages")}>
      <Text className="truncate" variant="caption" tone="muted">
        {t("showing_occurrences", { first, last, total })}
      </Text>
      <div className="flex shrink-0 gap-2">
        <Button disabled={pageIndex === 0} onClick={() => setPageIndex((current) => current - 1)} size="sm" variant="secondary">
          {t("previous_occurrences")}
        </Button>
        <Button disabled={pageIndex === pageCount - 1} onClick={() => setPageIndex((current) => current + 1)} size="sm" variant="secondary">
          {t("next_occurrences")}
        </Button>
      </div>
    </nav>
  )
}

function EventFocus({ event }: { event: CalendarEvent }) {
  useActionPublisher({ focus: { type: "calendar_event", id: JSON.stringify([event.source_id, event.id]), revision: event.starts_at } })
  return null
}

function EventCard({
  event,
  formatter,
  compact = false,
  durationResolution
}: {
  event: CalendarEvent
  formatter: Intl.DateTimeFormat
  compact?: boolean
  durationResolution?: DurationResolution
}) {
  const { t } = useT("calendar")
  const [expanded, setExpanded] = useState(false)

  const duration = typeof event.metadata.duration_seconds === "number" ? event.metadata.duration_seconds : null
  const displayDuration = durationResolution ?? resolveDuration(event)
  const taskPath = typeof event.metadata.scheduled_task_path === "string" ? event.metadata.scheduled_task_path : null
  const coworkerName = typeof event.metadata.coworker_name === "string" ? event.metadata.coworker_name : null
  const coworkerHandle = typeof event.metadata.coworker_handle === "string" ? event.metadata.coworker_handle : null
  const coworkerPath = typeof event.metadata.coworker_path === "string" ? event.metadata.coworker_path : null
  const mainChatPath = typeof event.metadata.main_chat_path === "string" ? event.metadata.main_chat_path : null
  const avatarUrl = typeof event.metadata.coworker_avatar_url === "string" ? event.metadata.coworker_avatar_url : null
  const accentHex = typeof event.metadata.coworker_accent_hex === "string" ? event.metadata.coworker_accent_hex : null
  const afterRun = typeof event.metadata.after_run === "string" ? event.metadata.after_run : null
  const systemKey = typeof event.metadata.system_key === "string" ? event.metadata.system_key : null
  const delayedReason = typeof event.metadata.delayed_reason === "string" ? event.metadata.delayed_reason : null
  const delayedReasonLabel = delayedReason ? t(`delay_reasons.${delayedReason}`, { defaultValue: delayedReason.replaceAll("_", " ") }) : null
  const details = (
    <div className="space-y-1">
      <Text variant="caption" tone="muted">
        {t("planned_time", { time: formatter.format(new Date(event.starts_at)) })}
      </Text>
      {event.actual_started_at ? (
        <Text variant="caption" tone="muted">
          {t("actual_time", {
            start: formatter.format(new Date(event.actual_started_at)),
            finish: event.actual_finished_at ? formatter.format(new Date(event.actual_finished_at)) : t("running")
          })}
        </Text>
      ) : null}
      {duration != null ? (
        <Text variant="caption" tone="muted">
          {t("duration", { seconds: duration.toFixed(1) })}
        </Text>
      ) : null}
      <Text variant="caption" tone="muted">
        {t("display_duration", {
          minutes: Math.round(displayDuration.seconds / 60),
          provenance: t(`duration_provenance.${displayDuration.provenance}`)
        })}
      </Text>
      {coworkerName ? (
        <Text variant="caption" tone="muted">
          {t("coworker_identity", { name: coworkerName, handle: coworkerHandle ? `@${coworkerHandle}` : "" })}
        </Text>
      ) : null}
      {afterRun ? (
        <Text variant="caption" tone="muted">
          {t("after_run", { policy: afterRun })}
        </Text>
      ) : null}
      {systemKey ? (
        <Text variant="caption" tone="muted">
          {t("system_schedule", { key: systemKey })}
        </Text>
      ) : null}
      {delayedReasonLabel ? (
        <Text variant="caption" tone="muted">
          {t("delayed_reason", { reason: delayedReasonLabel })}
        </Text>
      ) : null}
      <Link className="inline-block text-sm text-brand hover:underline" to={event.destination_path}>
        {t("open_owner")}
      </Link>
      {taskPath && taskPath !== event.destination_path ? (
        <Link className="ml-3 inline-block text-sm text-brand hover:underline" to={taskPath}>
          {t("open_schedule")}
        </Link>
      ) : null}
      {mainChatPath ? (
        <Link className="ml-3 inline-block text-sm text-brand hover:underline" to={mainChatPath}>
          {t("open_main_chat")}
        </Link>
      ) : null}
      {coworkerPath && coworkerPath !== event.destination_path ? (
        <Link className="ml-3 inline-block text-sm text-brand hover:underline" to={coworkerPath}>
          {t("open_coworker")}
        </Link>
      ) : null}
    </div>
  )
  return (
    <>
      <article
        className={`min-w-0 rounded border bg-surface-subtle ${displayDuration.estimated ? "border-dashed border-muted" : "border-border"} ${compact ? "h-full overflow-hidden" : "p-2"}`}
      >
        <button
          className={`w-full min-w-0 text-left ${compact ? "flex h-full items-start px-0.5" : ""}`}
          type="button"
          aria-expanded={expanded}
          onClick={() => setExpanded((value) => !value)}
          title={compact ? `${event.title} — ${formatter.format(new Date(event.starts_at))}` : undefined}
        >
          <span className={`flex min-w-0 items-center ${compact ? "gap-0.5" : "gap-2"}`}>
            {coworkerName && !compact ? <Avatar name={coworkerName} avatarUrl={avatarUrl} accentHex={accentHex} size="xs" /> : null}
            <Text className={`truncate font-medium ${compact ? "text-[10px] leading-3" : ""}`}>{event.title}</Text>
          </span>
        </button>
        {!compact ? (
          <>
            <Text variant="caption" tone="muted">
              {event.cadence?.band ? event.cadence.label : formatter.format(new Date(event.starts_at))}
            </Text>
            <span className="mt-1 inline-block rounded-full bg-surface px-2 py-0.5 text-xs">{event.state}</span>
          </>
        ) : null}
        {expanded ? <EventFocus event={event} /> : null}
        {expanded && !compact ? <div className="mt-2 border-t border-border pt-2">{details}</div> : null}
      </article>
      {compact ? (
        <Modal className={EVENT_DETAILS_MODAL_CLASS} label={event.title} onClose={() => setExpanded(false)} open={expanded}>
          <div className="mb-3 flex items-start justify-between gap-3 border-b border-border pb-3">
            <div className="flex min-w-0 items-center gap-2">
              {coworkerName ? <Avatar name={coworkerName} avatarUrl={avatarUrl} accentHex={accentHex} size="xs" /> : null}
              <Text className="font-medium">{event.title}</Text>
            </div>
            <button className="shrink-0 rounded border border-border px-2 py-1 text-sm" onClick={() => setExpanded(false)} type="button">
              {t("close_details")}
            </button>
          </div>
          <span className="mb-2 inline-block rounded-full bg-surface-subtle px-2 py-0.5 text-xs">{event.state}</span>
          {details}
        </Modal>
      ) : null}
    </>
  )
}

function startOfWeek(input: Date) {
  const date = new Date(input)
  date.setHours(0, 0, 0, 0)
  date.setDate(date.getDate() - ((date.getDay() + 6) % 7))
  return date
}

function decodeFilter(search: string): FilterTree {
  const encoded = new URLSearchParams(search).get("q")
  if (!encoded) return { and: [] }
  try {
    const base64 = encoded
      .replace(/-/g, "+")
      .replace(/_/g, "/")
      .padEnd(Math.ceil(encoded.length / 4) * 4, "=")
    const bytes = Uint8Array.from(atob(base64), (character) => character.charCodeAt(0))
    return JSON.parse(new TextDecoder().decode(bytes)) as FilterTree
  } catch {
    return { and: [] }
  }
}

function matchesFilters(event: CalendarEvent, tree: FilterTree) {
  return topFilterChildren(tree).every((node) => {
    const chip = ("not" in node ? node.not : node) as FilterChip
    if (!chip || !("field" in chip) || !["source", "category"].includes(chip.field) || !["is", "is_not"].includes(chip.op)) return false
    const actual = chip.field === "source" ? event.source_id : chip.field === "category" ? event.kind : null
    const equal = String(actual) === String(chip.value)
    return chip.op === "is_not" ? !equal : equal
  })
}
