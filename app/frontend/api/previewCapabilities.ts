import { deleteJson, getJson, postJson } from "./client"

// Server half of the preview capability broker. Only trusted Syrus chrome may
// call these; every call carries the signed preview token, and the server
// re-derives what that token and the signed-in user are allowed to authorize.
const BASE = "/api/v1/app/preview_capabilities"

export type PreviewCapabilityKind =
  "network" | "form_submit" | "navigate" | "download" | "clipboard_read" | "clipboard_write" | "camera" | "microphone" | "geolocation" | "external_asset"

export type PreviewGrantDuration = "once" | "session" | "always"

export type PreviewCapabilityTarget = {
  token: string
  capability: PreviewCapabilityKind
  url?: string
  method?: string
}

export type BrokeredResponse = {
  status: number
  headers: Record<string, string>
  body: string
  url: string
}

export type StandingPreviewGrant = {
  id: number
  capability: PreviewCapabilityKind
  scope: string
  repository_id: number | null
  created_at: string
}

export function checkPreviewCapability(target: PreviewCapabilityTarget) {
  return postJson<{ allowed: boolean; grant_id: number | null; duration: PreviewGrantDuration | null }>(`${BASE}/check`, target)
}

export function grantPreviewCapability(target: PreviewCapabilityTarget, duration: PreviewGrantDuration) {
  return postJson<{ grant_id: number; duration: PreviewGrantDuration; capability: PreviewCapabilityKind; scope: string }>(`${BASE}/grants`, {
    ...target,
    duration
  })
}

export function spendPreviewCapability(target: PreviewCapabilityTarget) {
  return postJson<{ ok: true; grant_id: number }>(`${BASE}/use`, target)
}

export function fetchBrokeredRequest(target: PreviewCapabilityTarget & { headers?: Record<string, string>; body?: string | null }) {
  return postJson<BrokeredResponse>(`${BASE}/fetch`, target)
}

export function listStandingPreviewGrants() {
  return getJson<{ grants: StandingPreviewGrant[] }>(`${BASE}/grants`)
}

export function revokeStandingPreviewGrant(id: number) {
  return deleteJson<void>(`${BASE}/grants/${id}`)
}
