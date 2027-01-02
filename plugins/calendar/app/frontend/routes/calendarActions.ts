import { useId, useLayoutEffect } from "react"
import { useActionPublisher } from "@app/pluginSdk"
import { zonedParts } from "./calendarLayout"

export type CalendarOperation = "today" | "date" | "range" | "source"
type Handler = (operation: CalendarOperation) => void
export const calendarViews = new Map<string, Handler>()

export function dayKey(date: Date) {
  return zonedParts(date, Intl.DateTimeFormat().resolvedOptions().timeZone).dayKey
}

export function useCalendarActions(selected: Date, start: Date, end: Date, version: number, perform: Handler) {
  const revision = [useId(), start.getTime(), end.getTime(), version].join(":")
  useLayoutEffect(() => {
    calendarViews.set(revision, perform)
    return () => {
      calendarViews.delete(revision)
    }
  }, [revision, perform])
  useActionPublisher({ current: { type: "calendar_day", id: dayKey(selected), revision } })
}
