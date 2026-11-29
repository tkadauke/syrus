import { getJson, patchJson } from "./client"

export type EnvironmentPolicy = {
  builder: Record<string, number>
  verification: { blocked_severities: string[]; prohibited_packages: string[] }
  base: Record<string, number>
  revocation: { severe_running_turns: "terminate" | "allow_to_finish" }
  cache: { max_bytes: number; max_concurrent_pulls: number; prefetch_active: boolean }
  scratch: { profile: "standard" | "executable_scratch"; size: string }
}

export type EnvironmentPolicyPayload = {
  policy: EnvironmentPolicy
  registry: { configured: boolean; url?: string; repository_prefix?: string; secure?: boolean; roles?: Record<string, boolean>; error?: string }
  network_rules_path: string
  message?: string
}

export const fetchEnvironmentPolicy = () => getJson<EnvironmentPolicyPayload>("/api/v1/app/admin/environment_policy")
export const updateEnvironmentPolicy = (policy: EnvironmentPolicy) =>
  patchJson<EnvironmentPolicyPayload>("/api/v1/app/admin/environment_policy", { environment_policy: policy })
