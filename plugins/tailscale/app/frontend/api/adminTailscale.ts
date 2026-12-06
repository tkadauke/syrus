import { getJson } from "@app/api/client"

export type AdminTailscaleStatus = {
  daemon_running: boolean
  connected: boolean
  hostname: string | null
  tailscale_url: string | null
  auth_key_present: boolean
  allowed_host: string | null
  allowed_host_configured: boolean
}

export function fetchAdminTailscaleStatus() {
  return getJson<AdminTailscaleStatus>("/api/v1/app/admin/tailscale/status")
}
