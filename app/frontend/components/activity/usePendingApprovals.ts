import { useEffect } from "react"
import { useQuery } from "@tanstack/react-query"
import { fetchPermissionRequestCount, fetchPermissionRequests } from "../../api/permissionRequests"

/** Shared by the desktop drawer trigger, the mobile Activity tabs and the panel so every surface reads one cache entry. */
export function usePendingApprovals() {
  const query = useQuery({ queryKey: ["permission_requests", "summary"], queryFn: () => fetchPermissionRequests(1, "", "summary"), staleTime: 30_000 })
  const countQuery = useQuery({ queryKey: ["permission_requests", "count"], queryFn: fetchPermissionRequestCount, refetchInterval: 30_000 })
  const countSummary = countQuery.data?.summary
  const cardSummary = query.data?.summary
  useEffect(() => {
    if (
      countSummary &&
      cardSummary &&
      (countSummary.pending_count !== cardSummary.pending_count ||
        countSummary.raw_pending_count !== cardSummary.raw_pending_count ||
        countSummary.blocked_agent_count !== cardSummary.blocked_agent_count)
    ) {
      void query.refetch()
    }
  }, [cardSummary, countSummary, query.refetch])
  const pending = (query.data?.requests ?? []).filter((request) => request.state === "pending")
  const pendingCount = countQuery.data?.summary?.pending_count ?? query.data?.summary?.pending_count ?? pending.length
  const blockedCount =
    countQuery.data?.summary?.blocked_agent_count ??
    query.data?.summary?.blocked_agent_count ??
    pending.filter((request) => request.checkpoint_state === "waiting").length
  return { query, pending, pendingCount, blockedCount }
}
