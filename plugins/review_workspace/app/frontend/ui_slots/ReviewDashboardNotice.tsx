import { Link } from "react-router-dom"
import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { withRoutePrefix } from "@app/lib/routing"

export default function ReviewDashboardNotice({ count, compact, prefix = "" }: { count?: number; compact?: boolean; prefix?: string }) {
  const { t } = useT("review_workspace")
  if (!count) return null

  if (compact) {
    return (
      <Link className="inline-flex min-h-10 items-center gap-1 text-sm font-semibold text-brand hover:underline" to={withRoutePrefix("/review", prefix)}>
        {t("dashboard_review", { count })} <span aria-hidden="true">→</span>
      </Link>
    )
  }

  return (
    <Notice contentClassName="flex flex-wrap items-center justify-between gap-2" role="status">
      <span>{t("dashboard_ready", { count })}</span>
      <Link className="font-semibold text-brand underline underline-offset-2" to={withRoutePrefix("/review", prefix)}>
        {t("open_review")}
      </Link>
    </Notice>
  )
}
