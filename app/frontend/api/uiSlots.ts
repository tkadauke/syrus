import { getJson } from "./client"
import type { UiSlotPanel } from "../pluginUiSlots"

export function fetchProfileUiSlots(id: string) {
  return getJson<{ panels: UiSlotPanel[] }>(`/api/v1/app/ui_slots/profile/${encodeURIComponent(id)}`)
}

export function fetchInstanceUiSlots() {
  return getJson<{ panels: UiSlotPanel[] }>("/api/v1/app/ui_slots/instance")
}
