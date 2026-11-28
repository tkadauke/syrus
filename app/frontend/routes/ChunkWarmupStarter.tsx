import { useEffect } from "react"
import { useQueryClient } from "@tanstack/react-query"
import { readInitialBootstrap } from "../api/bootstrap"
import { disableChunkWarmup, startChunkWarmup } from "../lib/chunkWarmup"
import { ADMIN_CHUNK_GROUP } from "./routeChunks"

/**
 * Starts background chunk warm-up after the first commit. Rendered after
 * StartupRenderMarker, whose layout effect marks `react_commit`; passive
 * effects run after every layout effect of the same commit, so warm-up can
 * never start before that milestone or join the startup download.
 *
 * Signed-out visitors warm nothing, and only admins warm admin pages. The Vite
 * dev server compiles modules on request, so warming there would transform the
 * whole app on every page load; development skips it.
 *
 * Warm-up yields to the page: while any query or mutation is in flight, and
 * for a quiet period after, it starts nothing, so a navigation's own chunk and
 * data never queue behind a background load.
 */
export function ChunkWarmupStarter() {
  const queryClient = useQueryClient()

  useEffect(() => {
    if (import.meta.env.MODE === "development") {
      disableChunkWarmup("dev_server")
      return
    }
    const user = readInitialBootstrap()?.current_user
    if (!user) {
      disableChunkWarmup("signed_out")
      return
    }
    startChunkWarmup({
      skipGroups: user.admin ? [] : [ADMIN_CHUNK_GROUP],
      isForegroundBusy: () => queryClient.isFetching() > 0 || queryClient.isMutating() > 0
    })
  }, [queryClient])

  return null
}
