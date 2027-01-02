import i18n from "@app/i18n"
import { actionAdapter, type ActionCommand, type ActionProvider } from "@app/pluginSdk"
import { routePrefix } from "@app/lib/routing"
import { calendarViews, type CalendarOperation } from "../routes/calendarActions"

function CalendarIcon({ className }: { className?: string }) {
  return (
    <svg aria-hidden="true" viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor" strokeWidth="2">
      <rect x="3" y="5" width="18" height="16" rx="2" />
      <path d="M7 3v4m10-4v4M3 10h18" />
    </svg>
  )
}

export default {
  source: "browser",
  commands(context) {
    const mounted = context.current?.type === "calendar_day"
    function command(id: number, key: CalendarOperation): ActionCommand {
      return {
        key,
        inventory: [id],
        group: i18n.t("calendar:nav"),
        label: i18n.t("calendar:actions." + key),
        aliases: [],
        icon: CalendarIcon,
        target: mounted ? "current" : "global",
        flow: key === "today" ? "direct" : "form",
        eligible: (scope) => !mounted || (!!scope.current && calendarViews.has(scope.current.revision)),
        prepare: actionAdapter(
          () => null,
          async ({ targets }) => {
            if (!mounted) {
              window.location.assign(routePrefix(context.route) + "/calendar?action=" + key)
              return { status: "handoff" }
            }
            const perform = calendarViews.get(targets[0].revision)
            if (!perform) return { status: "cancelled" }
            perform(key)
            return { status: key === "today" ? "completed" : "handoff" }
          }
        )
      }
    }
    return [command(549, "today"), command(550, "date"), command(551, "range"), command(552, "source")]
  }
} satisfies ActionProvider
