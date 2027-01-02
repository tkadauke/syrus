import { deleteJson, getJson, patchJson, postForm, postJson } from "./client"
import type { ProviderAvailability } from "./providerAvailability"
import type { ProviderRoutingOptions, ProviderRoutingRule } from "./providerRoutingRules"

export type CredentialsUser = {
  id: number
  email_address: string
  name: string | null
  first_name: string | null
  last_name: string | null
  profile_location: string | null
  profile_company: string | null
  profile_website: string | null
  display_name: string
  handle: string
  github_handle: string | null
  profile_bio: string | null
  avatar_url: string | null
  admin: boolean
  role: string
  agent_provider: string
  chat_provider: string | null
  codex_auth_mode: string
  agent_max_turns: number
  recent_chats_group_size: number
  provider_availability_pause_thresholds: Record<string, number>
  provider_availability_overrides: Record<string, unknown>
  scheduling_paused: boolean
  mobile_chat_auto_hide_header?: boolean
  question_eagerness: import("../components/QuestionEagernessFields").QuestionEagerness | null
  question_answer_timeout_seconds: number | null
  auto_approve_mode: string
  locale: string
}

export type CredentialStatus = {
  gemini_api_key: boolean
  github_token: boolean
  claude_oauth_token: boolean
  codex_api_key: boolean
  codex_auth_json: boolean
  muse_api_key?: boolean
  api_token: boolean | null
  api_tokens?: Array<{ id: number | null; name: string }>
}

export type GithubRateLimit = {
  remaining: number | null
  limit: number | null
  resource: string
  reset_at: string | null
  observed_at: string | null
}

export type PersonalDocument = {
  id: number
  kind: string
  filename: string | null
  content_type: string | null
  byte_size: number | null
  source_url: string | null
  created_at: string
  updated_at: string
  file_path: string | null
  origin: {
    kind: "personal" | "chat_upload" | "chat_capture"
    chat: { id: number; label: string; path: string } | null
  }
}

export type CredentialsOptions = {
  locales: string[]
  agent_providers: string[]
  agent_provider_labels?: Record<string, string>
  provider_account_credential_attributes?: Record<string, string[]>
  chat_providers: string[]
  chat_provider_labels?: Record<string, string>
  roles: string[]
  codex_auth_modes: string[]
  agent_max_turns: {
    min: number
    max: number
  }
  recent_chats_group_size: {
    min: number
    max: number
  }
  clearable_credentials: Array<{
    value: string
    label: string
  }>
  auto_approve_modes: Array<{
    value: string
    label: string
    preview: string
  }>
  provider_routing_options: ProviderRoutingOptions
}

export type CredentialsPayload = {
  credential_actions?: { revision: string; clearable: string[]; test_gemini: boolean }
  user: CredentialsUser
  credential_status: CredentialStatus
  github_rate_limit: GithubRateLimit | null
  provider_availability: Record<string, ProviderAvailability>
  provider_accounts?: ProviderAccount[]
  sign_in_identities?: SignInIdentity[]
  options: CredentialsOptions
  provider_routing_rules: ProviderRoutingRule[]
  message?: string
  new_api_token?: string
}

export type SignInIdentity = {
  id: number
  provider: string
  subject: string
  email: string | null
  name: string | null
  groups: string[]
  created_at: string
  updated_at: string
}

export type ProviderAccount = {
  action_revision?: string
  id: string
  provider_key: string
  name: string
  label: string | null
  display_label: string
  authentication_kind: string
  enabled: boolean
  position: number
  weight: number | null
  proactive_pause_threshold: number | null
  effective_proactive_pause_threshold: number
  max_concurrent_runs: number | null
  effective_max_concurrent_runs: number
  removable: boolean
  availability: ProviderAvailability
}

export type CredentialsCorePayload = Omit<CredentialsPayload, "options" | "provider_routing_rules">

export type CredentialsMutationPayload = Partial<Pick<CredentialsPayload, "user" | "credential_status" | "provider_availability">> & {
  provider?: string
  availability?: ProviderAvailability
  message?: string
  new_api_token?: string
}

export type CredentialTestResult = {
  credential: string
  ok: boolean
  message: string
  details: {
    login?: string
    scopes?: string[]
    accepted_scopes?: string[]
    missing_scopes?: string[]
    fine_grained?: boolean
    needs_repository_probe?: boolean
    probed_repository?: string
    workflow_file_write?: boolean
    checks_read?: boolean
    required_repository_permissions?: Record<string, string>
    missing_repository_permissions?: string[]
    unverified_repository_permissions?: string[]
    model?: string
    shared_credential?: string
  }
}

export type CredentialTestPayload = {
  credential_test: CredentialTestResult
  message?: string
}

export type PersonalDocumentsPayload = {
  documents: PersonalDocument[]
  pagination: {
    page: number
    per_page: number
    total: number
    total_pages: number
    first_item: number
    last_item: number
  }
  message?: string
}

export type CredentialsInput = {
  name: string
  first_name: string
  last_name: string
  handle: string
  profile_location: string
  profile_company: string
  profile_website: string
  github_handle: string
  profile_bio: string
  avatar_url: string
  role: string
  agent_provider: string
  chat_provider: string
  claude_oauth_token: string
  codex_auth_mode: string
  codex_api_key: string
  codex_auth_json: string
  gemini_api_key: string
  muse_api_key: string
  github_token: string
  agent_max_turns: number
  recent_chats_group_size: number
  provider_availability_pause_thresholds: Record<string, number>
  scheduling_paused: boolean
  mobile_chat_auto_hide_header: boolean
  question_eagerness: import("../components/QuestionEagernessFields").QuestionEagerness | null
  question_answer_timeout_seconds: number | null
  auto_approve_mode: string
  locale: string
}

export function fetchCredentials() {
  return getJson<CredentialsCorePayload>("/api/v1/app/credentials")
}

export function createProviderAccount(input: { provider_key: string; label?: string; authentication_kind?: string; credentials: Record<string, string> }) {
  return postJson<{ provider_account: ProviderAccount; message: string }>("/api/v1/app/provider_accounts", input)
}

export type ProviderAccountUpdate = Partial<
  Pick<ProviderAccount, "label" | "enabled" | "weight" | "proactive_pause_threshold" | "max_concurrent_runs" | "authentication_kind">
> & {
  credentials?: Record<string, string>
}

export function updateProviderAccount(id: string, input: ProviderAccountUpdate) {
  return patchJson<{ provider_account: ProviderAccount; message: string }>(`/api/v1/app/provider_accounts/${id}`, input)
}

export function removeProviderAccount(id: string, guard = "") {
  return deleteJson<{ id: string; message: string }>(`/api/v1/app/provider_accounts/${id}${guard}`)
}

export function testProviderAccount(id: string, guard = "") {
  return postJson<{ provider_account: ProviderAccount; message?: string }>(`/api/v1/app/provider_accounts/${id}/test${guard}`, {})
}

export function fetchCredentialOptions() {
  return getJson<{ options: CredentialsOptions }>("/api/v1/app/credentials/options")
}

export function fetchAccountProviderRoutingRules() {
  return getJson<{ provider_routing_rules: ProviderRoutingRule[] }>("/api/v1/app/credentials/provider_routing_rules")
}

export function fetchCredentialDocuments(search = "") {
  return getJson<PersonalDocumentsPayload>(`/api/v1/app/credentials/documents${search}`)
}

export function updateCredentials(values: CredentialsInput) {
  return patchJson<CredentialsMutationPayload>("/api/v1/app/credentials", {
    user: values
  })
}

export function recheckProviderAvailability(provider: string) {
  return postJson<CredentialsMutationPayload>("/api/v1/app/credentials/recheck_provider_availability", { provider })
}

export function overrideProviderAvailability(provider: string) {
  return postJson<CredentialsMutationPayload>("/api/v1/app/credentials/override_provider_availability", { provider })
}

// Onboarding-only: enables the exact plugin backing this agent provider,
// after the Configure Agent modal's connect panel reports success. 403s once
// the operator has finished first-run setup.
export function connectOnboardingProvider(provider: string) {
  return postJson<CredentialsMutationPayload>("/api/v1/app/credentials/connect_onboarding_provider", { provider })
}

// Saves only the GitHub token. The credentials controller updates just the
// keys present in the payload, so this leaves every other profile/credential
// field untouched — used by the onboarding "Configure GitHub" modal.
export function saveGithubToken(githubToken: string) {
  return savePartialCredentials({ github_token: githubToken })
}

// Partial save: only the provided keys are sent, and the controller updates
// just the keys present (blank write-only values are dropped server-side).
// A per-card save therefore can never clear another credential — clearing
// stays the explicit clear_credential endpoint.
export function savePartialCredentials(values: Partial<CredentialsInput>) {
  return patchJson<CredentialsMutationPayload>("/api/v1/app/credentials", {
    user: values
  })
}

export function clearCredential(credential: string, guard?: { action_account: string; action_revision: string }) {
  return postJson<CredentialsMutationPayload>("/api/v1/app/credentials/clear_credential", {
    ...guard,
    credential
  })
}

export function testGeminiKey(geminiApiKey: string, actionAccount?: string) {
  return postJson<CredentialTestPayload>("/api/v1/app/credentials/test_gemini_key", {
    action_account: actionAccount,
    gemini_api_key: geminiApiKey
  })
}

export function testCredential(credential: string) {
  return postJson<CredentialTestPayload>("/api/v1/app/credentials/test_credential", {
    credential
  })
}

// Probe a pasted-but-unsaved GitHub token. Classic token scopes are reported
// from OAuth headers; fine-grained tokens require a repository slug so Syrus
// can exercise workflow-file write capability before enabling save.
export function testGithubToken(githubToken: string, probeRepository = "") {
  return postJson<CredentialTestPayload>("/api/v1/app/credentials/test_github_token", {
    github_token: githubToken,
    probe_repository: probeRepository
  })
}

// Preflight: does `claude --print` already work on this machine using the
// operator's local Claude login? Lets the wizard skip token setup entirely.
export function testClaudeCli() {
  return postJson<CredentialTestPayload>("/api/v1/app/credentials/test_claude_cli")
}

export type ClaudeOauthStart = { authorize_url: string }
export type CodexOauthStart = { authorize_url: string; listener_started: boolean }

// Begin the Claude subscription OAuth flow; returns the authorize URL the
// modal opens. The provider shows a code to paste back.
export type ProviderAccountOauthTarget = { provider_account?: boolean; provider_account_id?: string; label?: string }
export type ProviderAccountOauthPayload = CredentialTestPayload & { provider_account?: ProviderAccount }

export function startClaudeOauth(target: ProviderAccountOauthTarget = {}) {
  return postJson<ClaudeOauthStart>("/api/v1/app/credentials/claude_oauth_start", target)
}

// Finish the Claude OAuth flow by exchanging the pasted code (raw or the
// `code#state` form). Saves + tests the token; returns the test result.
export function exchangeClaudeOauth(code: string, target: ProviderAccountOauthTarget = {}) {
  return postJson<ProviderAccountOauthPayload>("/api/v1/app/credentials/claude_oauth_exchange", {
    code,
    ...target
  })
}

export function startCodexOauth(target: ProviderAccountOauthTarget = {}) {
  return postJson<CodexOauthStart>("/api/v1/app/credentials/codex_oauth_start", target)
}

export function exchangeCodexOauth(code: string, target: ProviderAccountOauthTarget = {}) {
  return postJson<ProviderAccountOauthPayload>("/api/v1/app/credentials/codex_oauth_exchange", {
    code,
    ...target
  })
}

const tokenPath = "/api/v1/app/credentials/api_tokens"

export function createApiToken(name: string) {
  return postJson<CredentialsMutationPayload>(tokenPath, { name })
}

export function rotateApiToken(id: number | null) {
  return postJson<CredentialsMutationPayload>(id === null ? "/api/v1/app/credentials/rotate_api_token" : `${tokenPath}/${id}/rotate`)
}

export function revokeApiToken(id: number | null) {
  return deleteJson<CredentialsMutationPayload>(id === null ? "/api/v1/app/credentials/revoke_api_token" : `${tokenPath}/${id}`)
}

export function addCredentialDocuments(files: File[]) {
  const formData = new FormData()
  files.forEach((file) => formData.append("document[files][]", file))
  return postForm<PersonalDocumentsPayload>("/api/v1/app/credentials/documents", formData)
}

export function deleteCredentialDocument(id: number) {
  return deleteJson<{ id: number; message?: string }>(`/api/v1/app/credentials/documents/${id}`)
}
