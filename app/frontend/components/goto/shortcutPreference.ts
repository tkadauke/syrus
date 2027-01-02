import { useMutation, useQueryClient } from "@tanstack/react-query"
import { createContext } from "react"
import type { BootstrapPayload } from "../../api/bootstrap"
import { patchJson } from "../../api/client"

export const ShortcutPreference = createContext({
  actionsKey: ">" as string | null,
  enabled: true,
  saving: false,
  failed: false,
  toggle: () => {},
  reconcile: (_enabled: boolean) => {}
})

export function useShortcutPreference(user: BootstrapPayload["current_user"] | undefined) {
  const queryClient = useQueryClient()
  const enabled = user?.go_to_shortcuts_enabled ?? true

  function reconcile(value: boolean) {
    queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) => {
      if (!current?.current_user || current.current_user.id !== user?.id || current.current_user.go_to_shortcuts_enabled === value) return current
      return { ...current, current_user: { ...current.current_user, go_to_shortcuts_enabled: value } }
    })
  }

  const save = useMutation({
    mutationKey: ["navigation", "shortcuts", user?.id],
    mutationFn: (next: boolean) => patchJson<{ enabled: boolean }>("/api/v1/app/navigation/shortcuts", { enabled: next }),
    onSuccess: (result) => reconcile(result.enabled)
  })

  return {
    actionsKey: enabled && !save.isPending ? ">" : null,
    enabled: enabled && !save.isPending,
    saving: save.isPending,
    failed: save.isError,
    toggle: () => save.mutate(!enabled),
    reconcile
  }
}
