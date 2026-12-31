import { useState } from "react"
import { Link } from "react-router-dom"
import { useT } from "../../hooks/useT"
import { withRoutePrefix } from "../../lib/routing"
import { PermissionRequestCard } from "../PermissionRequestCard"
import { ActivityState } from "./ActivityState"
import { usePendingApprovals } from "./usePendingApprovals"

/** Approvals tab content. Cards keep their full hierarchy; resolved requests retire as the shared query updates. */
export function ApprovalsActivityPanel({ navigateTo, prefix }: { navigateTo: (to: string) => void; prefix: string }) {
  const { t } = useT("settings")
  const [resolved, setResolved] = useState<number | null>(null)
  const { query, pending } = usePendingApprovals()

  const inboxPath = withRoutePrefix("/permissions/inbox", prefix)

  return (
    <div className="space-y-3 p-4">
      {resolved != null ? (
        <p role="status" className="text-sm text-text-secondary">
          {t("settings:approval_inbox.resolved", { count: resolved })}
        </p>
      ) : null}
      {query.isPending ? (
        <ActivityState kind="loading" />
      ) : query.isError && !query.data ? (
        <ActivityState kind="error" message={t("approval_inbox.load_error")} />
      ) : pending.length ? (
        pending.map((request) => <PermissionRequestCard onResolved={setResolved} key={request.id} request={request} />)
      ) : (
        <ActivityState kind="empty" message={t("approval_inbox.empty_pending")} />
      )}
      <Link
        className="inline-block text-sm font-semibold text-brand hover:underline"
        onClick={(event) => {
          event.preventDefault()
          navigateTo(inboxPath)
        }}
        to={inboxPath}
      >
        {t("approval_inbox.view_all")}
      </Link>
    </div>
  )
}
