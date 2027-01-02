import { useEffect } from "react"

// The server-backed panels mount after the browser's initial fragment scroll.
export function useAdminSection(...ids: string[]) {
  const id = window.location.hash.slice(1)
  const selected = ids.includes(id) ? id : undefined
  useEffect(() => {
    if (selected) document.getElementById(selected)?.scrollIntoView?.({ block: "center" })
  }, [selected])
}
