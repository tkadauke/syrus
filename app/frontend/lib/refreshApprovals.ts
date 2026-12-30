import type { QueryClient } from "@tanstack/react-query"

// Any approval can change multiple lists and the waiting state of other
// origins. Let the server recount groups and checkpoints after the commit.
export async function refreshApprovals(client: QueryClient) {
  const filters = {
    predicate: ({ queryKey }: { queryKey: readonly unknown[] }) =>
      ["permission_requests", "permission_rules", "permission_history", "chats"].includes(String(queryKey[0])) ||
      (queryKey[0] === "jobs" && queryKey[2] === "detail")
  }
  await client.cancelQueries(filters)
  await client.invalidateQueries(filters)
}
