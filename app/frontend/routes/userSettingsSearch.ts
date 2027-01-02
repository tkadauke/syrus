import { routingDestinations } from "../components/providerRoutingDestinations"
import { useQuery } from "@tanstack/react-query"
import { fetchCredentialOptions } from "../api/credentials"
import { fetchPlatformIdentities } from "../api/platformIdentities"
import { fetchApprovalDelegations } from "../api/permissions"
import { fetchSetup } from "../api/setup"
import type { SidebarPluginPage } from "../api/sidebarPages"
import { fetchThemes } from "../api/themes"
import type { SettingsPage } from "../components/settingsSearch/search"
import { useT } from "../hooks/useT"
import { advancedViews, modes, notificationPreferenceKinds, tokenKeys } from "./userSettingOptions"

type Fields = NonNullable<SettingsPage["fields"]>
type Item = { key: string; label: string; path: string; groupId: string | null }

export function useUserSettingsPages(items: Item[], plugins: SidebarPluginPage[], enabled: boolean, aliases: Record<string, string[]> = {}): SettingsPage[] {
  const { t } = useT("settings")
  // Share the forms' query caches. Only option labels and availability belong in search.
  const { data: options } = useQuery({ queryKey: ["credential-options"], queryFn: fetchCredentialOptions, enabled, select: (data) => data.options })
  const setup = useQuery({ queryKey: ["setup"], queryFn: fetchSetup, enabled, select: (data) => !data.first_successful_job_completed })
  const { data: aiEnabled } = useQuery({ queryKey: ["approval_delegations"], queryFn: fetchApprovalDelegations, enabled, select: (data) => data.enabled })
  const { data: custom } = useQuery({ queryKey: ["themes"], queryFn: fetchThemes, enabled, select: (data) => data.themes.some((theme) => !theme.built_in) })
  const { data: platforms } = useQuery({
    queryKey: ["platform_identities"],
    queryFn: fetchPlatformIdentities,
    enabled,
    select: (data) => data.available_platforms
  })
  const fields = (section: string, keys: string[]): Fields => keys.map((id) => ({ id, label: t(`${section}.${id}`) }))
  const routingOptions = options?.provider_routing_options
  const panel = routingOptions?.action_strategies?.some((option) => option.value === "panel")
  const routing: Fields = [
    { id: "provider-routing", label: t("provider_routing.account_title"), aliases: [t("provider_routing.new_rule")] },
    ...[
      "rule_name",
      "trigger",
      "action_type",
      "routing_strategy",
      "provider",
      "model",
      "effort",
      "account",
      "hold_reason",
      "resumption_policy",
      "resume_time",
      ...(panel ? ["panel_consensus", "panel_required_approvals", "panel_unavailable", "panel_min_members"] : [])
    ].map((key) => ({ id: "routing-" + key, label: t(`provider_routing.${key}`) })),
    { id: "routing-conditions", label: t("provider_routing.conditions.title"), aliases: [t("provider_routing.conditions.add")] },
    ...routingDestinations.map(({ id, labelKey }) => ({ id, label: t(labelKey) }))
  ]
  const credentialAliases: Record<string, string[]> = {
    github: ["PAT", t("github_token.step_pat_label")],
    claude: [t("credential_cards.claude_manual_label")],
    codex: [t("credential_cards.codex_api_key_label"), t("credential_cards.codex_auth_json_label")],
    muse: [t("credential_cards.muse_api_key_label")]
  }
  const byPage: Record<string, Fields> = {
    profile: fields("account_settings", [
      "display_name",
      "first_name",
      "last_name",
      "handle",
      "company",
      "location",
      "website",
      "github_handle",
      "role",
      "avatar_url",
      "profile_bio",
      "security_heading",
      "email_address",
      "new_password",
      "confirm_new_password",
      "passkeys_heading",
      "sign_in_identities_heading"
    ]),
    preferences: [
      { id: "question-eagerness", label: t("question_eagerness.title") },
      { id: "answer-timeout", label: t("question_eagerness.timeout") },
      { id: "language", label: t("account_settings.language"), aliases: [t("search_aliases.locale")] },
      ...fields("account_settings", [
        "recent_chats_group_size",
        "pause_scheduling",
        "mobile_chat_auto_hide_header",
        "reset_tours",
        "browser_permissions_heading",
        "motion_permission_label"
      ])
    ],
    agent_settings: [
      ...fields("account_settings", ["agent_provider", "max_turns", "provider_availability_heading", "auto_approval_fallback"]),
      ...(options?.agent_providers ?? []).map((provider) => ({
        id: `threshold-${provider}`,
        label: t("account_settings.provider_availability_threshold", { provider: options?.agent_provider_labels?.[provider] ?? provider })
      })),
      ...routing
    ],
    credentials: [
      ...(setup.data ? ["github", "claude", "codex", "muse", "gemini", "agy"] : ["github"]).map((provider) => ({
        id: `credential-${provider}`,
        label: t(`credential_cards.${provider}_title`),
        aliases: credentialAliases[provider]
      })),
      ...(setup.data ? fields("credential_cards", ["codex_auth_mode"]) : []),
      ...(!setup.data && !setup.isPending
        ? [
            { id: "subscriptions", label: t("provider_accounts.title"), aliases: [t("provider_accounts.add")] },
            ...["provider", "name", "credential", ...(options?.agent_providers.includes("codex") ? ["auth_method"] : [])].map((key) => ({
              id: "subscription-" + key,
              label: `${t("provider_accounts.add")} · ${t(`provider_accounts.${key}`)}`,
              aliases: key === "credential" ? [t("provider_accounts.api_key"), t("provider_accounts.manual_alternative")] : []
            })),
            ...(options?.agent_providers.some((key) => key === "claude" || key === "codex")
              ? [{ id: "subscription-oauth", label: t("provider_accounts.oauth_code"), aliases: ["OAuth"] }]
              : []),
            ...(options?.has_provider_accounts
              ? [
                  {
                    id: "subscription-enabled",
                    label: t("provider_accounts.enabled"),
                    aliases: [t("provider_accounts.disable"), t("provider_accounts.enable")]
                  },
                  { id: "subscription-rename", label: t("provider_accounts.rename") },
                  ...fields("provider_accounts", ["weight", "threshold", "max_concurrent_runs"])
                ]
              : [])
          ]
        : []),
      ...routing,
      ...(options?.chat_providers.length ? fields("credential_cards", ["chat_provider_heading"]) : []),
      ...fields("account_settings", ["api_token_heading", "token_name"]),
      { id: "mcp-bridge", label: t("mcp_bridge.heading") },
      { id: "bridge-name", label: `${t("mcp_bridge.heading")} · ${t("mcp_bridge.name_label")}` }
    ],
    notifications: [
      ...notificationPreferenceKinds.map(({ kind, labelKey }) => ({
        id: kind,
        label: t(labelKey),
        aliases: kind === "chat_mention" ? [] : [t(`common:native_notifications.${kind}`)]
      })),
      ...fields("notifications", ["approval_delivery", "approval_external", "approval_batch", "approval_quiet", "quiet_start", "quiet_end", "time_zone"]),
      ...plugins.flatMap((page) => page.notification_settings ?? [])
    ],
    permissions: [
      { id: "mode_label", label: t("permissions.mode_label"), aliases: [t("permissions.modes.simple"), t("permissions.modes.advanced")] },
      ...fields("permissions", ["profile_title", "profile_for"]).map((field) => ({ ...field, to: "/settings/permissions?view=profile" })),
      ...(aiEnabled
        ? ["ai.provider", "capability", "ai.resource_type", "ai.scope"].map((key) => ({
            id: "delegation-" + key,
            label: t(`permissions.${key}`),
            to: "/settings/permissions?view=ai_approval"
          }))
        : []),
      ...advancedViews.map((view) => ({
        id: "permissions-" + view,
        label: t(`permissions.views.${view}`),
        to: `/settings/permissions?view=${view}`
      }))
    ],
    themes: [
      ...fields("themes", ["custom_heading"]),
      ...(custom
        ? [
            ...fields("themes", ["order_aria", "light_tokens", "dark_tokens"]),
            { id: "theme-name", label: t("themes.name") },
            ...modes.flatMap((mode) =>
              tokenKeys.map((token) => ({
                id: `${mode}-${token}`,
                label: t("themes.token_label", { mode: t(`themes.${mode}`), token }),
                aliases: [token.replaceAll("-", " ")]
              }))
            )
          ]
        : [])
    ],
    connected_platforms: (platforms ?? []).map(({ platform }) => ({
      id: `platform-${platform}`,
      label: t(`connected_platforms.platforms.${platform}`, { defaultValue: platform })
    }))
  }
  return items.map(({ key, label, path, groupId }) => {
    const plugin = groupId === null ? plugins.find((page) => page.section === "settings" && page.id === key) : undefined
    const fields = plugin ? plugin.settings : byPage[key]
    const fieldTerms = new Set(fields?.flatMap((field) => [field.label, ...(field.aliases ?? [])]).map((term) => term.toLocaleLowerCase()))
    return {
      id: key,
      label,
      to: path,
      scope: "user",
      fields,
      aliases: plugin ? plugin.navigation?.aliasKeys?.map((key) => t(key)) : aliases[path]?.filter((alias) => !fieldTerms.has(alias.toLocaleLowerCase()))
    }
  })
}
