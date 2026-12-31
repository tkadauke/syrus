import type { SeenToursPayload } from "../api/me"
import { PageHeading, SectionHeading } from "../components/Heading"
import { routePrefix, withRoutePrefix } from "../lib/routing"
import { Button } from "../components/Button"
import { Checkbox } from "../components/Checkbox"
import { Input } from "../components/Input"
import { Select } from "../components/Select"
import { Form, Pill, Surface } from "../components/ui"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { FormEvent } from "react"
import { useEffect, useState } from "react"
import type { TFunction } from "i18next"
import { Link, useLocation } from "react-router-dom"
import i18n from "../i18n"
import { markPublicLocaleReconciled, supportedLocale } from "../i18n/publicLocale"
import type { BootstrapPayload } from "../api/bootstrap"
import { useT } from "../hooks/useT"
import { usePageTitle } from "../hooks/usePageTitle"
import { NoticeToast } from "../components/NoticeToast"
import { OnboardingEmptyState, useSetupStatusState } from "../components/OnboardingEmptyState"
import {
  AgyCredentialCard,
  cacheCredentials,
  ClaudeCredentialCard,
  CodexCredentialCard,
  GeminiCredentialCard,
  GithubCredentialCard,
  MuseCredentialCard
} from "../components/credentials/CredentialCard"
import {
  fetchCredentials,
  fetchCredentialOptions,
  fetchAccountProviderRoutingRules,
  overrideProviderAvailability,
  createApiToken,
  revokeApiToken,
  savePartialCredentials,
  recheckProviderAvailability,
  updateCredentials,
  type CredentialsInput,
  type CredentialsPayload
} from "../api/credentials"
import { deleteJson } from "../api/client"
import { errorMessage } from "../lib/errorMessage"
import { PanelMessage } from "../components/PanelMessage"
import { QuestionEagernessFields } from "../components/QuestionEagernessFields"
import { useConfirm } from "../hooks/useConfirm"
import { deletePasskey, fetchPasskeyRegistrationOptions, fetchPasskeys, registerPasskey, type PasskeyRecord } from "../api/passkeys"
import { isPasskeySupported, registerNewPasskey } from "../lib/passkey"
import { signInWithPasskey } from "../lib/passkey"
import {
  confirmAccountPasskey,
  confirmAccountPassword,
  fetchAccountSecurity,
  fetchAccountSecurityPasskeyOptions,
  updateAccountSecurity
} from "../api/accountSecurity"
import type { ProviderAvailability, ProviderUsageWindow } from "../api/providerAvailability"
import { ProviderRoutingRulesEditor } from "../components/ProviderRoutingRulesEditor"
import { McpBridgeTokensPanel } from "../components/McpBridgeTokensPanel"
import { ProviderAccountsPanel } from "../components/ProviderAccountsPanel"
import {
  clearPersistedMotionPermission,
  MOTION_PERMISSION_CHANGED_EVENT,
  readPersistedMotionPermissionState,
  type MotionPermissionStorageState
} from "../lib/shakeToReportPermission"

const queryKey = ["credentials"] as const
const optionsQueryKey = ["credential-options"] as const
const routingQueryKey = ["credential-provider-routing-rules"] as const
type AccountSettingsSection = "profile" | "credentials" | "agent" | "preferences"

export function CredentialsRoute() {
  const { t } = useT("settings")
  return <AccountSettingsPage description={t("account_settings.credentials_description")} label={t("nav.credentials")} section="credentials" />
}

export function AccountProfileRoute() {
  const { t } = useT("settings")
  return <AccountSettingsPage description={t("account_settings.profile_description")} label={t("nav.profile")} section="profile" />
}

export function AgentSettingsRoute() {
  const { t } = useT("settings")
  return <AccountSettingsPage description={t("account_settings.agent_settings_description")} label={t("nav.agent_settings")} section="agent" />
}

export function PreferencesRoute() {
  const { t } = useT("settings")
  return <AccountSettingsPage description={t("account_settings.preferences_description")} label={t("nav.preferences")} section="preferences" />
}

function AccountSettingsPage({ description, label, section }: { description: string; label: string; section: AccountSettingsSection }) {
  const { t } = useT("settings")
  usePageTitle(label)
  const [notice, setNotice] = useState<string | null>(null)

  return (
    <main aria-label={label} className="mx-auto max-w-4xl space-y-6 p-6">
      <header>
        <PageHeading>{label}</PageHeading>
        <p className="mt-1 text-sm text-gray-600 dark:text-gray-400">{description}</p>
      </header>

      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      <CredentialsAccountPanel onNotice={setNotice} section={section} />
    </main>
  )
}

function CredentialsAccountPanel({ onNotice, section }: { onNotice: (message: string | null) => void; section: AccountSettingsSection }) {
  const { t } = useT("settings")
  const credentials = useQuery({
    queryKey,
    queryFn: fetchCredentials
  })
  const options = useQuery({ queryKey: optionsQueryKey, queryFn: fetchCredentialOptions })
  const routing = useQuery({ queryKey: routingQueryKey, queryFn: fetchAccountProviderRoutingRules })

  useEffect(() => {
    if (credentials.data?.message) onNotice(credentials.data.message)
  }, [credentials.data?.message, onNotice])

  return (
    <>
      {credentials.isPending || options.isPending || routing.isPending ? <PanelMessage>{t("account_settings.loading_credentials")}</PanelMessage> : null}
      {credentials.isError ? <CredentialsError error={credentials.error} /> : null}
      {options.isError ? <CredentialsError error={options.error} /> : null}
      {routing.isError ? <CredentialsError error={routing.error} /> : null}
      {credentials.isSuccess && options.isSuccess && routing.isSuccess ? (
        <CredentialsView onNotice={onNotice} payload={{ ...credentials.data, ...options.data, ...routing.data }} section={section} />
      ) : null}
    </>
  )
}

function CredentialsView({
  payload,
  onNotice,
  section
}: {
  payload: CredentialsPayload
  onNotice: (message: string | null) => void
  section: AccountSettingsSection
}) {
  const { t } = useT("settings")
  const location = useLocation()
  const { setupStatus, loading: setupLoading } = useSetupStatusState()
  const prefix = routePrefix(location.pathname)

  if (section === "credentials") {
    // The guided per-provider cards belong to first-run setup. Once setup is
    // done (or its state is unknown) the subscription manager is the single
    // place to manage agent-provider accounts.
    const onboarding = Boolean(setupStatus && !setupStatus.first_successful_job_completed)
    return (
      <>
        {onboarding ? (
          <OnboardingEmptyState
            fallbackDescription={t("account_settings.setup_credentials_description")}
            fallbackTitle={t("account_settings.setup_title")}
            prefix={prefix}
            setupStatus={setupStatus}
          />
        ) : null}
        <GithubCredentialCard onNotice={onNotice} payload={payload} />
        {onboarding ? (
          <>
            {/* Guided first-run cards, unchanged from the setup flow. */}
            <ClaudeCredentialCard onNotice={onNotice} payload={payload} />
            <CodexCredentialCard onNotice={onNotice} payload={payload} />
            <MuseCredentialCard onNotice={onNotice} payload={payload} />
            <GeminiCredentialCard onNotice={onNotice} payload={payload} />
            <AgyCredentialCard onNotice={onNotice} payload={payload} />
          </>
        ) : null}
        {onboarding || setupLoading ? null : <ProviderAccountsPanel onNotice={onNotice} payload={payload} />}
        <ProviderRoutingRulesEditor
          basePath="/api/v1/app/credentials/provider_routing_rules"
          description={t("provider_routing.account_description")}
          onSaved={() => onNotice(t("provider_routing.updated_notice"))}
          options={payload.options.provider_routing_options}
          queryKey={routingQueryKey}
          rules={payload.provider_routing_rules}
          title={t("provider_routing.account_title")}
        />
        {payload.options.chat_providers.length > 0 ? <ChatProviderPanel onNotice={onNotice} payload={payload} prefix={prefix} /> : null}
        {payload.user.admin ? <ApiTokenPanel onNotice={onNotice} payload={payload} /> : null}
        <McpBridgeTokensPanel />
      </>
    )
  }

  return (
    <>
      {section === "agent" ? (
        <p className="text-sm text-text-secondary" data-testid="agent-subscriptions-link">
          {t("provider_accounts.manage_elsewhere")}{" "}
          <Link className="text-brand underline hover:no-underline" to={withRoutePrefix("/credentials", prefix)}>
            {t("provider_accounts.manage_link")}
          </Link>
        </p>
      ) : null}
      <CredentialsForm key={`${payload.user.id}:${section}`} onNotice={onNotice} payload={payload} prefix={prefix} section={section} />
      {section === "profile" ? (
        <AccountSecurityPanel emailAddress={payload.user.email_address} identities={payload.sign_in_identities || []} onNotice={onNotice} />
      ) : null}
    </>
  )
}

// Chat provider pick, saved immediately per-change (partial PATCH) — the
// credentials page no longer has a global Save.
function ChatProviderPanel({ payload, onNotice, prefix }: { payload: CredentialsPayload; onNotice: (message: string | null) => void; prefix: string }) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const chatProvider = payload.user.chat_provider || ""
  const save = useMutation({
    mutationFn: (provider: string) => savePartialCredentials({ chat_provider: provider }),
    onSuccess: (updated) => {
      // cacheCredentials strips the server's generic "Credentials updated."
      // message before caching, so the payload-message effect cannot
      // overwrite the specific notice below.
      cacheCredentials(queryClient, updated)
      onNotice(t("credential_cards.chat_provider_saved_notice"))
    }
  })

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-5">
      <SectionHeading>{t("credential_cards.chat_provider_heading")}</SectionHeading>
      <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("credential_cards.chat_provider_desc")}</p>
      {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("account_settings.save_error"))}</PanelMessage> : null}
      <Select
        aria-label={t("credential_cards.chat_provider_heading")}
        className="mt-3"
        disabled={save.isPending}
        onChange={(event) => save.mutate(event.target.value)}
        value={payload.options.chat_providers.includes(chatProvider) ? chatProvider : ""}
      >
        <option disabled value="">
          {t("account_settings.select_provider")}
        </option>
        {payload.options.chat_providers.map((provider) => (
          <option key={provider} value={provider}>
            {providerLabel(payload, provider, "chat")}
          </option>
        ))}
      </Select>
      <p className="mt-2 text-xs text-gray-500 dark:text-gray-400">
        {t("credential_cards.chat_provider_see_also")}{" "}
        <Link className="text-brand underline hover:no-underline" to={withRoutePrefix("/settings/agent", prefix)}>
          {t("nav.agent_settings")}
        </Link>{" "}
        {t("credential_cards.chat_provider_see_also_middle")}{" "}
        <Link className="text-brand underline hover:no-underline" to={withRoutePrefix("/repositories", prefix)}>
          {t("repositories.heading")}
        </Link>
        {t("credential_cards.chat_provider_see_also_suffix")}
      </p>
    </section>
  )
}

function CredentialsForm({
  payload,
  onNotice,
  prefix,
  section
}: {
  payload: CredentialsPayload
  onNotice: (message: string | null) => void
  prefix: string
  section: AccountSettingsSection
}) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const [values, setValues] = useState<CredentialsInput>(inputFromPayload(payload))

  const resetTours = useMutation({
    mutationFn: (): Promise<SeenToursPayload> => deleteJson("/api/v1/app/tours/reset"),
    onSuccess: (result) => {
      queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) =>
        current?.current_user ? { ...current, current_user: { ...current.current_user, seen_tours: result.seen_tours } } : current
      )
      onNotice(t("account_settings.reset_tours_notice"))
    }
  })
  const roleOptions = payload.options.roles || ["developer", "product_owner"]
  const sectionNoticeKey: Partial<Record<AccountSettingsSection, string>> = {
    preferences: "account_settings.preferences_saved_notice",
    profile: "account_settings.profile_saved_notice",
    agent: "account_settings.agent_settings_saved_notice"
  }
  const save = useMutation({
    mutationFn: () => updateCredentials(values),
    onSuccess: (updated) => {
      // cacheCredentials strips the server's generic "Credentials updated."
      // message before caching so the payload-message effect in
      // CredentialsAccountPanel cannot overwrite the section-specific notice.
      cacheCredentials(queryClient, updated)
      if (section === "preferences") {
        const locale = supportedLocale(values.locale)
        if (locale) markPublicLocaleReconciled(locale)
        void queryClient.invalidateQueries({ queryKey: ["me"] })
        void queryClient.invalidateQueries({ queryKey: ["bootstrap"] })
      }
      setValues(inputFromPayload({ ...payload, ...updated }))
      const key = sectionNoticeKey[section]
      onNotice(key ? t(key) : (updated.message ?? ""))
    }
  })

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    onNotice(null)
    save.mutate()
  }

  const selectedAutoApprove = payload.options.auto_approve_modes.find((option) => option.value === values.auto_approve_mode)

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-5">
      <form className="space-y-5" onSubmit={submit}>
        {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("account_settings.save_error"))}</PanelMessage> : null}

        {section === "profile" ? (
          <>
            <Form.Field>
              <Form.Label>{t("account_settings.display_name")}</Form.Label>
              <Form.Input onChange={(event) => setValues({ ...values, name: event.target.value })} type="text" value={values.name} />
            </Form.Field>

            <div className="grid gap-4 sm:grid-cols-2">
              <Form.Field>
                <Form.Label>{t("account_settings.first_name")}</Form.Label>
                <Form.Input
                  maxLength={80}
                  onChange={(event) => setValues({ ...values, first_name: event.target.value })}
                  type="text"
                  value={values.first_name}
                />
              </Form.Field>

              <Form.Field>
                <Form.Label>{t("account_settings.last_name")}</Form.Label>
                <Form.Input maxLength={80} onChange={(event) => setValues({ ...values, last_name: event.target.value })} type="text" value={values.last_name} />
              </Form.Field>
            </div>
            <Form.Field>
              <Form.Label>{t("account_settings.handle")}</Form.Label>
              <Form.Input
                autoComplete="off"
                maxLength={32}
                minLength={3}
                onChange={(event) => setValues({ ...values, handle: event.target.value.toLowerCase() })}
                pattern="[a-z0-9_-]{3,32}"
                required
                type="text"
                value={values.handle}
              />
              <Form.HelpText>{t("account_settings.handle_help")}</Form.HelpText>
            </Form.Field>
            <div className="grid gap-4 sm:grid-cols-2">
              <Form.Field>
                <Form.Label>{t("account_settings.company")}</Form.Label>
                <Form.Input onChange={(event) => setValues({ ...values, profile_company: event.target.value })} type="text" value={values.profile_company} />
              </Form.Field>

              <Form.Field>
                <Form.Label>{t("account_settings.location")}</Form.Label>
                <Form.Input onChange={(event) => setValues({ ...values, profile_location: event.target.value })} type="text" value={values.profile_location} />
              </Form.Field>
            </div>

            <Form.Field>
              <Form.Label>{t("account_settings.website")}</Form.Label>
              <Form.Input onChange={(event) => setValues({ ...values, profile_website: event.target.value })} type="url" value={values.profile_website} />
            </Form.Field>

            <Form.Field>
              <Form.Label>{t("account_settings.github_handle")}</Form.Label>
              <Form.Input
                maxLength={100}
                onChange={(event) => setValues({ ...values, github_handle: event.target.value })}
                type="text"
                value={values.github_handle}
              />
            </Form.Field>

            <Form.Field>
              <Form.Label>{t("account_settings.role")}</Form.Label>
              <Form.Select onChange={(event) => setValues({ ...values, role: event.target.value })} value={values.role}>
                {roleOptions.map((role) => (
                  <option key={role} value={role}>
                    {roleLabel(role, t)}
                  </option>
                ))}
              </Form.Select>
            </Form.Field>

            <Form.Field>
              <Form.Label>{t("account_settings.avatar_url")}</Form.Label>
              <Form.Input maxLength={500} onChange={(event) => setValues({ ...values, avatar_url: event.target.value })} type="url" value={values.avatar_url} />
            </Form.Field>

            <Form.Field>
              <Form.Label>{t("account_settings.profile_bio")}</Form.Label>
              <Form.Textarea
                maxLength={1000}
                onChange={(event) => setValues({ ...values, profile_bio: event.target.value })}
                rows={4}
                value={values.profile_bio}
              />
            </Form.Field>
          </>
        ) : null}

        {section === "agent" ? (
          <Form.Field>
            <Form.Label>{t("account_settings.agent_provider")}</Form.Label>
            <Form.Select onChange={(event) => setValues({ ...values, agent_provider: event.target.value })} value={values.agent_provider}>
              {payload.options.agent_providers.map((provider) => (
                <option key={provider} value={provider}>
                  {providerLabel(payload, provider)}
                </option>
              ))}
            </Form.Select>
            <Form.HelpText>
              {t("account_settings.agent_provider_see_also")}{" "}
              <Link className="text-brand underline hover:no-underline" to={withRoutePrefix("/credentials", prefix)}>
                {t("nav.credentials")}
              </Link>{" "}
              {t("account_settings.agent_provider_see_also_middle")}{" "}
              <Link className="text-brand underline hover:no-underline" to={withRoutePrefix("/repositories", prefix)}>
                {t("repositories.heading")}
              </Link>
              {t("account_settings.agent_provider_see_also_suffix")}
            </Form.HelpText>
          </Form.Field>
        ) : null}

        {section === "agent" ? (
          <Form.Field>
            <Form.Label>{t("account_settings.max_turns")}</Form.Label>
            <Form.Input
              max={payload.options.agent_max_turns.max}
              min={payload.options.agent_max_turns.min}
              onChange={(event) => setValues({ ...values, agent_max_turns: Number(event.target.value) })}
              type="number"
              value={values.agent_max_turns}
            />
          </Form.Field>
        ) : null}

        {section === "agent" ? <ProviderAvailabilitySettings onNotice={onNotice} payload={payload} setValues={setValues} values={values} /> : null}

        {section === "agent" ? (
          <ProviderRoutingRulesEditor
            basePath="/api/v1/app/credentials/provider_routing_rules"
            description={t("provider_routing.account_description")}
            onSaved={() => onNotice(t("provider_routing.updated_notice"))}
            options={payload.options.provider_routing_options}
            queryKey={routingQueryKey}
            rules={payload.provider_routing_rules}
            title={t("provider_routing.account_title")}
          />
        ) : null}

        {section === "preferences" ? (
          <QuestionEagernessFields
            eagerness={values.question_eagerness}
            onChange={(question_eagerness, question_answer_timeout_seconds) => setValues({ ...values, question_eagerness, question_answer_timeout_seconds })}
            timeoutSeconds={values.question_answer_timeout_seconds}
          />
        ) : null}

        {section === "preferences" ? (
          <Form.Field>
            <Form.Label>{t("account_settings.language")}</Form.Label>
            <Form.Select
              onChange={(event) => {
                const locale = event.target.value
                setValues({ ...values, locale })
                i18n.changeLanguage(locale)
              }}
              value={values.locale}
            >
              <option value="en">{t("account_settings.lang_english")}</option>
              <option value="de">{t("account_settings.lang_deutsch")}</option>
              <option value="la">{t("account_settings.lang_latina")}</option>
            </Form.Select>
          </Form.Field>
        ) : null}

        {section === "preferences" ? (
          <Form.Field>
            <Form.Label>{t("account_settings.recent_chats_group_size")}</Form.Label>
            <Form.Input
              max={payload.options.recent_chats_group_size.max}
              min={payload.options.recent_chats_group_size.min}
              onChange={(event) => setValues({ ...values, recent_chats_group_size: Number(event.target.value) })}
              type="number"
              value={values.recent_chats_group_size}
            />
            <Form.HelpText>{t("account_settings.recent_chats_group_size_desc")}</Form.HelpText>
          </Form.Field>
        ) : null}

        {section === "preferences" ? (
          <Checkbox
            aria-label={t("account_settings.aria_pause_scheduling")}
            checked={values.scheduling_paused}
            className="mt-1"
            label={
              <>
                <span className="block font-medium text-gray-700 dark:text-gray-300">{t("account_settings.pause_scheduling")}</span>
                <span className="mt-1 block text-xs text-gray-500 dark:text-gray-400">{t("account_settings.pause_scheduling_desc")}</span>
              </>
            }
            onChange={(event) => setValues({ ...values, scheduling_paused: event.target.checked })}
          />
        ) : null}

        {section === "preferences" ? (
          <Checkbox
            aria-label={t("account_settings.aria_mobile_chat_auto_hide_header")}
            checked={values.mobile_chat_auto_hide_header}
            className="mt-1"
            label={
              <>
                <span className="block font-medium text-gray-700 dark:text-gray-300">{t("account_settings.mobile_chat_auto_hide_header")}</span>
                <span className="mt-1 block text-xs text-gray-500 dark:text-gray-400">{t("account_settings.mobile_chat_auto_hide_header_desc")}</span>
              </>
            }
            onChange={(event) => setValues({ ...values, mobile_chat_auto_hide_header: event.target.checked })}
          />
        ) : null}

        {section === "preferences" ? (
          <Form.Field>
            <Form.Label>{t("account_settings.reset_tours")}</Form.Label>
            <Form.HelpText>{t("account_settings.reset_tours_desc")}</Form.HelpText>
            <button
              className="mt-1 rounded bg-gray-100 dark:bg-gray-800 px-3 py-1.5 text-sm font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-700 disabled:cursor-not-allowed disabled:opacity-50"
              disabled={resetTours.isPending}
              onClick={() => resetTours.mutate()}
              type="button"
            >
              {t("account_settings.reset_tours_button")}
            </button>
          </Form.Field>
        ) : null}

        {section === "preferences" ? <BrowserPermissionsPanel onNotice={onNotice} /> : null}

        {section === "agent" ? (
          <Form.Field>
            <Form.Label>{t("account_settings.auto_approval_fallback")}</Form.Label>
            <Form.Select onChange={(event) => setValues({ ...values, auto_approve_mode: event.target.value })} value={values.auto_approve_mode}>
              {payload.options.auto_approve_modes.map((option) => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
            </Form.Select>
            {selectedAutoApprove?.preview ? <Form.HelpText>{selectedAutoApprove.preview}</Form.HelpText> : null}
          </Form.Field>
        ) : null}

        <Button disabled={save.isPending} type="submit" variant="primary">
          {save.isPending ? t("account_settings.saving") : t("account_settings.save")}
        </Button>
      </form>
    </section>
  )
}

function BrowserPermissionsPanel({ onNotice }: { onNotice: (message: string | null) => void }) {
  const { t } = useT("settings")
  const [motionPermissionState, setMotionPermissionState] = useState<MotionPermissionStorageState>(() => readPersistedMotionPermissionState())
  const [resetNotice, setResetNotice] = useState<string | null>(null)
  const statusKey = motionPermissionState.storageAvailable ? (motionPermissionState.permission ?? "not_set") : "storage_unavailable"
  const canReset = motionPermissionState.storageAvailable && motionPermissionState.permission != null

  useEffect(() => {
    function refreshMotionPermissionState() {
      setMotionPermissionState(readPersistedMotionPermissionState())
      setResetNotice(null)
    }

    window.addEventListener(MOTION_PERMISSION_CHANGED_EVENT, refreshMotionPermissionState)
    window.addEventListener("focus", refreshMotionPermissionState)
    window.addEventListener("storage", refreshMotionPermissionState)
    document.addEventListener("visibilitychange", refreshMotionPermissionState)

    return () => {
      window.removeEventListener(MOTION_PERMISSION_CHANGED_EVENT, refreshMotionPermissionState)
      window.removeEventListener("focus", refreshMotionPermissionState)
      window.removeEventListener("storage", refreshMotionPermissionState)
      document.removeEventListener("visibilitychange", refreshMotionPermissionState)
    }
  }, [])

  function resetMotionPermission() {
    onNotice(null)
    if (clearPersistedMotionPermission()) {
      setMotionPermissionState(readPersistedMotionPermissionState())
      setResetNotice(t("account_settings.browser_permissions_reset_notice"))
    } else {
      setMotionPermissionState({ permission: null, storageAvailable: false })
      setResetNotice(t("account_settings.browser_permissions_reset_unavailable_notice"))
    }
  }

  return (
    <Form.Field>
      <Form.Label>{t("account_settings.browser_permissions_heading")}</Form.Label>
      <Form.HelpText>{t("account_settings.browser_permissions_desc")}</Form.HelpText>
      <div aria-label={t("account_settings.browser_permissions_heading")} className={browserPermissionRowClass} role="region">
        <div className="min-w-0">
          <p className="text-sm font-medium text-text-primary">{t("account_settings.motion_permission_label")}</p>
          <p className="mt-1 text-xs text-text-muted">{t("account_settings.motion_permission_desc")}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <Pill tone={motionPermissionStatusTone(statusKey)}>{t(`account_settings.motion_permission_status.${statusKey}`)}</Pill>
          <Button disabled={!canReset} onClick={resetMotionPermission} size="sm" type="button" variant="secondary">
            {t("account_settings.browser_permissions_reset")}
          </Button>
        </div>
        {resetNotice ? (
          <p className="text-xs font-medium text-success-text sm:col-span-2" role="status">
            {resetNotice}
          </p>
        ) : null}
      </div>
    </Form.Field>
  )
}

const browserPermissionRowClass =
  "mt-2 grid gap-3 rounded-[var(--radius-panel)] border border-border bg-surface-inset p-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center"

function motionPermissionStatusTone(status: string) {
  if (status === "granted") return "success"
  if (status === "denied" || status === "unavailable" || status === "storage_unavailable") return "warning"
  return "neutral"
}

const passkeysQueryKey = ["passkeys"] as const

function PasskeysPanel({ ensureSudo }: { ensureSudo: (action: () => void | Promise<void>) => void }) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const { confirm, dialog } = useConfirm()
  const [adding, setAdding] = useState(false)
  const [nickname, setNickname] = useState("")
  const [addError, setAddError] = useState<string | null>(null)
  const [addPending, setAddPending] = useState(false)

  const passkeys = useQuery({
    queryKey: passkeysQueryKey,
    queryFn: fetchPasskeys
  })

  const remove = useMutation({
    mutationFn: (id: number) => deletePasskey(id),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: passkeysQueryKey })
    }
  })

  async function handleAdd() {
    ensureSudo(addPasskey)
  }

  async function addPasskey() {
    setAddError(null)
    setAddPending(true)
    try {
      await registerNewPasskey(nickname, fetchPasskeyRegistrationOptions, registerPasskey)
      setAdding(false)
      setNickname("")
      void queryClient.invalidateQueries({ queryKey: passkeysQueryKey })
    } catch (err) {
      if (err instanceof DOMException && err.name === "NotAllowedError") {
        // user cancelled — no error message
      } else {
        setAddError(errorMessage(err, t("account_settings.passkeys_add_error")))
      }
    } finally {
      setAddPending(false)
    }
  }

  async function handleRemove(passkey: PasskeyRecord) {
    if (await confirm({ message: t("account_settings.passkeys_confirm_remove"), destructive: true })) {
      ensureSudo(() => remove.mutateAsync(passkey.id))
    }
  }

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-5">
      <SectionHeading>{t("account_settings.passkeys_heading")}</SectionHeading>
      <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("account_settings.passkeys_desc")}</p>

      {passkeys.isError ? <PanelMessage tone="error">{errorMessage(passkeys.error, t("account_settings.passkeys_load_error"))}</PanelMessage> : null}
      {remove.isError ? <PanelMessage tone="error">{errorMessage(remove.error, t("account_settings.passkeys_remove_error"))}</PanelMessage> : null}

      {passkeys.isSuccess && passkeys.data.length === 0 ? (
        <p className="mt-3 text-sm text-gray-500 dark:text-gray-400">{t("account_settings.passkeys_empty")}</p>
      ) : null}

      {passkeys.isSuccess && passkeys.data.length > 0 ? (
        <ul className="mt-3 divide-y divide-gray-100 dark:divide-gray-800">
          {passkeys.data.map((passkey) => (
            <li className="flex items-center justify-between gap-4 py-2" key={passkey.id}>
              <div className="min-w-0">
                <p className="text-sm font-medium text-gray-800 dark:text-gray-200 truncate">{passkey.nickname || t("account_settings.passkeys_unnamed")}</p>
                <p className="text-xs text-gray-500 dark:text-gray-400">
                  {t("account_settings.passkeys_added")}: {new Date(passkey.created_at).toLocaleDateString()}
                  {passkey.last_used_at ? ` · ${t("account_settings.passkeys_last_used")}: ${new Date(passkey.last_used_at).toLocaleDateString()}` : ""}
                </p>
              </div>
              <button
                className="shrink-0 rounded bg-red-50 dark:bg-red-950/40 px-3 py-1.5 text-sm font-medium text-red-700 dark:text-red-300 hover:bg-red-100 dark:hover:bg-red-950/60 disabled:opacity-50"
                disabled={remove.isPending}
                onClick={() => handleRemove(passkey)}
                type="button"
              >
                {t("account_settings.passkeys_remove")}
              </button>
            </li>
          ))}
        </ul>
      ) : null}

      {adding ? (
        <div className="mt-3 flex items-center gap-2">
          <Input
            aria-label={t("account_settings.passkeys_nickname_label")}
            disabled={addPending}
            maxLength={100}
            onChange={(event) => setNickname(event.target.value)}
            placeholder={t("account_settings.passkeys_nickname_placeholder")}
            type="text"
            value={nickname}
          />
          <Button className="shrink-0" disabled={addPending} onClick={handleAdd} variant="primary">
            {addPending ? t("account_settings.passkeys_saving") : t("account_settings.passkeys_save")}
          </Button>
          <button
            className="shrink-0 rounded bg-gray-100 dark:bg-gray-800 px-3 py-1.5 text-sm font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-700"
            disabled={addPending}
            onClick={() => {
              setAdding(false)
              setNickname("")
              setAddError(null)
            }}
            type="button"
          >
            {t("account_settings.passkeys_cancel")}
          </button>
        </div>
      ) : isPasskeySupported() ? (
        <button
          className="mt-3 rounded bg-gray-100 dark:bg-gray-800 px-3 py-1.5 text-sm font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-700"
          onClick={() => {
            setAdding(true)
            setAddError(null)
          }}
          type="button"
        >
          {t("account_settings.passkeys_add")}
        </button>
      ) : null}

      {addError ? <PanelMessage tone="error">{addError}</PanelMessage> : null}
      {dialog}
    </section>
  )
}

function AccountSecurityPanel({
  emailAddress,
  identities,
  onNotice
}: {
  emailAddress: string
  identities: NonNullable<CredentialsPayload["sign_in_identities"]>
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const security = useQuery({ queryKey: ["account-security"], queryFn: fetchAccountSecurity })
  const [email, setEmail] = useState(emailAddress)
  const [password, setPassword] = useState("")
  const [passwordConfirmation, setPasswordConfirmation] = useState("")
  const [confirmationPassword, setConfirmationPassword] = useState("")
  const [pendingAction, setPendingAction] = useState<(() => void | Promise<void>) | null>(null)
  const [error, setError] = useState<string | null>(null)

  function ensureSudo(action: () => void | Promise<void>) {
    if (security.data?.sudo_mode) void action()
    else setPendingAction(() => action)
  }

  async function finishConfirmation(confirm: () => Promise<unknown>) {
    setError(null)
    try {
      await confirm()
      await queryClient.invalidateQueries({ queryKey: ["account-security"] })
      const action = pendingAction
      setPendingAction(null)
      setConfirmationPassword("")
      if (action) await action()
    } catch (err) {
      // handled-error-expected: the confirmation panel renders the retryable authentication error.
      setError(errorMessage(err, t("account_settings.sudo_error")))
    }
  }

  async function saveEmail() {
    try {
      const result = await updateAccountSecurity({ email_address: email })
      setEmail(result.user.email_address)
      onNotice(t("account_settings.email_saved_notice"))
      void queryClient.invalidateQueries({ queryKey: ["credentials"] })
      void queryClient.invalidateQueries({ queryKey: ["bootstrap"] })
    } catch (err) {
      // handled-error-expected: the account form renders validation and authorization errors inline.
      setError(errorMessage(err, t("account_settings.email_save_error")))
    }
  }

  async function savePassword() {
    try {
      await updateAccountSecurity({ password, password_confirmation: passwordConfirmation })
      setPassword("")
      setPasswordConfirmation("")
      onNotice(t("account_settings.password_saved_notice"))
    } catch (err) {
      // handled-error-expected: the account form renders validation and authorization errors inline.
      setError(errorMessage(err, t("account_settings.password_save_error")))
    }
  }

  return (
    <div className="space-y-6">
      <Surface>
        <SectionHeading>{t("account_settings.security_heading")}</SectionHeading>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("account_settings.security_desc")}</p>
        {error ? <PanelMessage tone="error">{error}</PanelMessage> : null}
        <div className="mt-4 space-y-4">
          <Form.Field>
            <Form.Label>{t("account_settings.email_address")}</Form.Label>
            <Form.Input autoComplete="email" onChange={(event) => setEmail(event.target.value)} type="email" value={email} />
          </Form.Field>
          <Button onClick={() => ensureSudo(saveEmail)} variant="primary">
            {t("account_settings.change_email")}
          </Button>
          <div className="grid gap-4 sm:grid-cols-2">
            <Form.Field>
              <Form.Label>{t("account_settings.new_password")}</Form.Label>
              <Form.Input autoComplete="new-password" minLength={8} onChange={(event) => setPassword(event.target.value)} type="password" value={password} />
            </Form.Field>
            <Form.Field>
              <Form.Label>{t("account_settings.confirm_new_password")}</Form.Label>
              <Form.Input
                autoComplete="new-password"
                minLength={8}
                onChange={(event) => setPasswordConfirmation(event.target.value)}
                type="password"
                value={passwordConfirmation}
              />
            </Form.Field>
          </div>
          <Button disabled={!password || !passwordConfirmation} onClick={() => ensureSudo(savePassword)} variant="primary">
            {t("account_settings.change_password")}
          </Button>
        </div>
      </Surface>

      {pendingAction ? (
        <section aria-label={t("account_settings.sudo_heading")} className="rounded border border-brand bg-brand-subtle p-5">
          <SectionHeading>{t("account_settings.sudo_heading")}</SectionHeading>
          <p className="mt-1 text-sm text-muted">{t("account_settings.sudo_desc")}</p>
          {security.data?.password ? (
            <div className="mt-3 flex gap-2">
              <Input
                aria-label={t("account_settings.current_password")}
                autoComplete="current-password"
                onChange={(event) => setConfirmationPassword(event.target.value)}
                type="password"
                value={confirmationPassword}
              />
              <Button onClick={() => finishConfirmation(() => confirmAccountPassword(confirmationPassword))} variant="primary">
                {t("account_settings.confirm_identity")}
              </Button>
            </div>
          ) : null}
          {security.data?.passkey && isPasskeySupported() ? (
            <Button
              className="mt-3"
              onClick={() =>
                finishConfirmation(() =>
                  signInWithPasskey(fetchAccountSecurityPasskeyOptions, (credential, challenge) =>
                    confirmAccountPasskey(credential, challenge).then(() => ({ redirect_to: "" }))
                  )
                )
              }
            >
              {t("account_settings.confirm_with_passkey")}
            </Button>
          ) : null}
          {security.data?.sign_in_providers.map((provider) => (
            <a className="mt-3 block text-sm text-brand underline" href={provider.href} key={provider.key}>
              {t("account_settings.confirm_with_provider", { provider: provider.display_name })}
            </a>
          ))}
          <Button className="mt-3" onClick={() => setPendingAction(null)}>
            {t("account_settings.passkeys_cancel")}
          </Button>
        </section>
      ) : null}

      <PasskeysPanel ensureSudo={ensureSudo} />
      <SignInIdentitiesPanel identities={identities} />
    </div>
  )
}

function SignInIdentitiesPanel({ identities }: { identities: NonNullable<CredentialsPayload["sign_in_identities"]> }) {
  const { t } = useT("settings")
  return (
    <Surface aria-labelledby="linked-sign-in-identities-heading" role="region">
      <SectionHeading id="linked-sign-in-identities-heading">{t("account_settings.sign_in_identities_heading")}</SectionHeading>
      <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("account_settings.sign_in_identities_desc")}</p>
      {identities.length === 0 ? (
        <p className="mt-3 text-sm text-gray-500 dark:text-gray-400">{t("account_settings.sign_in_identities_empty")}</p>
      ) : (
        <ul className="mt-3 divide-y divide-gray-100 dark:divide-gray-800">
          {identities.map((identity) => (
            <li className="py-2" key={identity.id}>
              <p className="text-sm font-medium text-gray-800 dark:text-gray-200">{identity.provider}</p>
              <p className="text-xs text-gray-500 dark:text-gray-400">{identity.name || identity.email || identity.subject}</p>
            </li>
          ))}
        </ul>
      )}
    </Surface>
  )
}

type CreatedApiToken = { id: number | undefined; token: string }
const createdApiTokenKey = ["api-token-created"] as const

function ApiTokenPanel({ payload, onNotice }: { payload: CredentialsPayload; onNotice: (message: string | null) => void }) {
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  // The plaintext is shown once and tied to the id of the token it belongs to.
  // It lives under its own cache key (not in the shared credentials payload)
  // so it survives this panel remounting but is cleared when that exact token
  // is revoked.
  const { data: created = null } = useQuery<CreatedApiToken | null>({
    queryKey: createdApiTokenKey,
    queryFn: () => null,
    enabled: false,
    staleTime: Infinity,
    gcTime: Infinity
  })
  const setCreated = (next: CreatedApiToken | null | ((current: CreatedApiToken | null) => CreatedApiToken | null)) =>
    queryClient.setQueryData<CreatedApiToken | null>(createdApiTokenKey, (current) => (typeof next === "function" ? next(current ?? null) : next))
  const [name, setName] = useState("")
  const tokens = payload.api_tokens ?? []
  const activeTokens = tokens.filter((token) => !token.revoked_at)
  const newToken = created && (created.id === undefined || activeTokens.some((token) => token.id === created.id)) ? created.token : ""
  const create = useMutation({
    mutationFn: createApiToken,
    onSuccess: (updated) => {
      cacheCredentials(queryClient, updated)
      setCreated(updated.new_api_token ? { id: updated.new_api_token_id, token: updated.new_api_token } : null)
      setName("")
      onNotice(updated.message || t("account_settings.api_token_created"))
    }
  })
  const revoke = useMutation({
    mutationFn: revokeApiToken,
    onSuccess: (updated, revokedId) => {
      cacheCredentials(queryClient, updated)
      setCreated((current) => (current && current.id === revokedId ? null : current))
      onNotice(updated.message || t("account_settings.api_token_revoked"))
    }
  })

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-5">
      <SectionHeading>{t("account_settings.api_token_heading")}</SectionHeading>
      <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("account_settings.api_token_desc")}</p>

      {newToken ? (
        <div className="mt-3 rounded border border-emerald-200 dark:border-emerald-800 bg-emerald-50 dark:bg-emerald-950/40 p-3">
          <div className="text-xs font-medium uppercase text-emerald-700 dark:text-emerald-300">{t("account_settings.new_token")}</div>
          <code className="mt-1 block break-all font-mono text-sm">{newToken}</code>
        </div>
      ) : null}

      {activeTokens.length === 0 ? <p className="mt-3 text-xs text-amber-600 dark:text-amber-300">{t("account_settings.no_token")}</p> : null}

      {create.isError ? <PanelMessage tone="error">{errorMessage(create.error, t("account_settings.api_token_create_error"))}</PanelMessage> : null}
      {revoke.isError ? <PanelMessage tone="error">{errorMessage(revoke.error, t("account_settings.api_token_revoke_error"))}</PanelMessage> : null}

      {activeTokens.length > 0 ? (
        <ul className="mt-3 divide-y divide-border rounded border border-border">
          {activeTokens.map((token) => (
            <li className="flex items-center justify-between gap-3 px-3 py-2" key={token.id}>
              <div className="min-w-0">
                <div className="truncate text-sm font-medium text-text-primary">{token.name}</div>
                <div className="text-xs text-text-secondary">
                  {t("account_settings.token_created", { date: new Date(token.created_at).toLocaleDateString() })}
                  {" · "}
                  {token.last_used_at
                    ? t("account_settings.token_last_used", { date: new Date(token.last_used_at).toLocaleDateString() })
                    : t("account_settings.token_never_used")}
                </div>
              </div>
              <button
                aria-label={t("account_settings.revoke_named", { name: token.name })}
                className="shrink-0 rounded bg-red-50 dark:bg-red-950/40 px-3 py-1.5 text-sm font-medium text-red-700 dark:text-red-300 hover:bg-red-100 dark:hover:bg-red-950/60 disabled:text-red-300 dark:disabled:text-red-500"
                disabled={revoke.isPending}
                onClick={async () => {
                  if (await confirm({ message: t("account_settings.revoke_confirm", { name: token.name }), destructive: true })) revoke.mutate(token.id)
                }}
                type="button"
              >
                {t("account_settings.revoke")}
              </button>
            </li>
          ))}
        </ul>
      ) : null}

      <form
        className="mt-3 flex gap-2"
        onSubmit={(event) => {
          event.preventDefault()
          create.mutate(name.trim())
        }}
      >
        <Input
          aria-label={t("account_settings.token_name_label")}
          maxLength={100}
          onChange={(event) => setName(event.target.value)}
          placeholder={t("account_settings.token_name_placeholder")}
          value={name}
        />
        <button
          className="rounded bg-gray-200 dark:bg-gray-700 px-3 py-1.5 text-sm font-medium text-gray-800 dark:text-gray-200 hover:bg-gray-300 disabled:bg-gray-100 dark:disabled:bg-gray-800"
          disabled={create.isPending}
          type="submit"
        >
          {t("account_settings.generate_token")}
        </button>
      </form>
      {dialog}
    </section>
  )
}

function CredentialsError({ error }: { error: Error }) {
  const { t } = useT("settings")
  return <PanelMessage tone="error">{errorMessage(error, t("account_settings.load_error"))}</PanelMessage>
}

function inputFromPayload(payload: CredentialsPayload): CredentialsInput {
  const chatProvider = payload.user.chat_provider || ""

  return {
    name: payload.user.name || "",
    first_name: payload.user.first_name || "",
    last_name: payload.user.last_name || "",
    handle: payload.user.handle || "",
    profile_location: payload.user.profile_location || "",
    profile_company: payload.user.profile_company || "",
    profile_website: payload.user.profile_website || "",
    github_handle: payload.user.github_handle || "",
    profile_bio: payload.user.profile_bio || "",
    avatar_url: payload.user.avatar_url || "",
    role: payload.user.role,
    agent_provider: payload.user.agent_provider,
    chat_provider: payload.options.chat_providers.includes(chatProvider) ? chatProvider : "",
    claude_oauth_token: "",
    codex_auth_mode: payload.user.codex_auth_mode,
    codex_api_key: "",
    codex_auth_json: "",
    gemini_api_key: "",
    muse_api_key: "",
    github_token: "",
    agent_max_turns: payload.user.agent_max_turns,
    recent_chats_group_size: payload.user.recent_chats_group_size,
    provider_availability_pause_thresholds: payload.user.provider_availability_pause_thresholds || { claude: 10, codex: 10 },
    scheduling_paused: payload.user.scheduling_paused,
    mobile_chat_auto_hide_header: payload.user.mobile_chat_auto_hide_header === true,
    question_eagerness: payload.user.question_eagerness,
    question_answer_timeout_seconds: payload.user.question_answer_timeout_seconds,
    auto_approve_mode: payload.user.auto_approve_mode,
    locale: payload.user.locale
  }
}

function ProviderAvailabilitySettings({
  payload,
  values,
  setValues,
  onNotice
}: {
  payload: CredentialsPayload
  values: CredentialsInput
  setValues: (values: CredentialsInput) => void
  onNotice: (message: string | null) => void
}) {
  const { t, i18n } = useT("settings")
  const queryClient = useQueryClient()
  const recheck = useMutation({
    mutationFn: recheckProviderAvailability,
    onSuccess: (updated) => {
      cacheCredentials(queryClient, updated)
      void queryClient.invalidateQueries({ queryKey: ["me"] })
      onNotice(updated.message || t("account_settings.provider_availability_rechecked"))
    }
  })
  const override = useMutation({
    mutationFn: overrideProviderAvailability,
    onSuccess: (updated) => {
      cacheCredentials(queryClient, updated)
      void queryClient.invalidateQueries({ queryKey: ["me"] })
      onNotice(updated.message || t("account_settings.provider_availability_overridden"))
    }
  })

  return (
    <div className="space-y-3 rounded border border-gray-200 p-3 dark:border-gray-700">
      <div>
        <h3 className="text-sm font-medium text-gray-700 dark:text-gray-300">{t("account_settings.provider_availability_heading")}</h3>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("account_settings.provider_availability_desc")}</p>
      </div>
      {payload.options.agent_providers.map((provider) => {
        const availability = payload.provider_availability?.[provider]
        const threshold = values.provider_availability_pause_thresholds?.[provider] ?? 10
        const usageReset = providerUsageReset(availability, t, i18n.resolvedLanguage)
        const usageWindows = providerUsageWindowEntries(availability)
        const usageTextClass = availability?.usage_exhausted ? "text-red-700 dark:text-red-300" : "text-gray-500 dark:text-gray-400"
        return (
          <div className="grid gap-3 rounded border border-gray-100 p-3 dark:border-gray-800 sm:grid-cols-[1fr_auto] sm:items-center" key={provider}>
            <div className="min-w-0">
              <Form.Field>
                <Form.Label>{t("account_settings.provider_availability_threshold", { provider: providerLabel(payload, provider) })}</Form.Label>
                <Form.Input
                  className="max-w-32"
                  max={100}
                  min={0}
                  onChange={(event) =>
                    setValues({
                      ...values,
                      provider_availability_pause_thresholds: {
                        ...values.provider_availability_pause_thresholds,
                        [provider]: Number(event.target.value)
                      }
                    })
                  }
                  type="number"
                  value={threshold}
                />
              </Form.Field>
              <div className={`mt-1 space-y-0.5 text-xs ${usageTextClass}`}>
                {availability?.usage_exhausted ? (
                  <p>
                    {availability.message}
                    {usageReset ? (
                      <span title={usageReset.absolute}> {t("account_settings.provider_availability_resets_in", { time: usageReset.relative })}</span>
                    ) : null}
                  </p>
                ) : usageWindows.length > 0 ? (
                  usageWindows.map((window, index) => {
                    const windowReset = providerUsageWindowReset(window, t, i18n.resolvedLanguage)
                    return (
                      <p key={window.label || index}>
                        {window.remaining_percent != null
                          ? t("account_settings.provider_availability_window_remaining", { label: window.label, percent: Math.round(window.remaining_percent) })
                          : t("account_settings.provider_availability_no_usage")}
                        {windowReset ? (
                          <span title={windowReset.absolute}> {t("account_settings.provider_availability_resets_in", { time: windowReset.relative })}</span>
                        ) : null}
                      </p>
                    )
                  })
                ) : (
                  <p>
                    {availability?.usage?.remaining_percent != null
                      ? t("account_settings.provider_availability_remaining", { percent: Math.round(availability.usage.remaining_percent) })
                      : t("account_settings.provider_availability_no_usage")}
                    {usageReset ? (
                      <span title={usageReset.absolute}> {t("account_settings.provider_availability_resets_in", { time: usageReset.relative })}</span>
                    ) : null}
                  </p>
                )}
                {availability?.override_active ? <p>{t("account_settings.provider_availability_override_active")}</p> : null}
              </div>
            </div>
            <div className="flex flex-wrap gap-2">
              <Button disabled={recheck.isPending} onClick={() => recheck.mutate(provider)} size="sm" variant="secondary">
                {t("account_settings.provider_availability_recheck")}
              </Button>
              <Button disabled={override.isPending} onClick={() => override.mutate(provider)} size="sm" variant="secondary">
                {t("account_settings.provider_availability_override")}
              </Button>
            </div>
          </div>
        )
      })}
      {recheck.isError ? <PanelMessage tone="error">{errorMessage(recheck.error, t("account_settings.provider_recheck_error"))}</PanelMessage> : null}
      {override.isError ? <PanelMessage tone="error">{errorMessage(override.error, t("account_settings.provider_override_error"))}</PanelMessage> : null}
    </div>
  )
}

function titleize(value: string) {
  if (value === "agy") return "Antigravity"
  return value.replace(/_/g, " ").replace(/\b\w/g, (match) => match.toUpperCase())
}

function roleLabel(role: string, t: TFunction) {
  return t(`account_settings.role_options.${role}`, { defaultValue: titleize(role) })
}

function providerLabel(payload: CredentialsPayload, provider: string, kind: "agent" | "chat" = "agent") {
  const labels = kind === "chat" ? payload.options.chat_provider_labels : payload.options.agent_provider_labels
  return labels?.[provider] || titleize(provider)
}

function providerUsageReset(availability: ProviderAvailability | undefined, t: TFunction, locale?: string) {
  const now = new Date()
  const resetAt =
    futureResetCandidate(providerUsageResetCandidates(availability, now), now) || futureResetCandidate([parseTimestamp(availability?.retry_after)], now)

  if (!resetAt) return null

  return {
    absolute: resetAt.toLocaleString(locale),
    relative: formatRelativeReset(resetAt, t, now)
  }
}

function providerUsageWindowEntries(availability?: ProviderAvailability): ProviderUsageWindow[] {
  return Object.values(availability?.usage?.windows || {}).filter((window): window is ProviderUsageWindow => Boolean(window))
}

function providerUsageWindowReset(window: ProviderUsageWindow, t: TFunction, locale?: string) {
  const now = new Date()
  const resetAt = futureResetCandidate([parseTimestamp(window.reset_at)], now)

  if (!resetAt) return null

  return {
    absolute: resetAt.toLocaleString(locale),
    relative: formatRelativeReset(resetAt, t, now)
  }
}

function futureResetCandidate(candidates: Array<Date | null>, now: Date) {
  return candidates
    .filter((date): date is Date => Boolean(date))
    .filter((date) => date.getTime() >= now.getTime())
    .sort((a, b) => a.getTime() - b.getTime())[0]
}

function providerUsageResetCandidates(availability: ProviderAvailability | undefined, now: Date) {
  return [
    ...Object.values(availability?.usage?.windows || {}).map((window) => parseTimestamp(window?.reset_at)),
    ...usageSnapshotResetCandidates(availability?.usage?.evidence?.details, availability?.usage?.observed_at, now),
    ...usageSnapshotResetCandidates(availability?.evidence?.current?.details, availability?.evidence?.current?.observed_at, now)
  ]
}

function usageSnapshotResetCandidates(details: Record<string, unknown> | null | undefined, observedAtValue: string | null | undefined, now: Date) {
  const snapshot = recordValue(details?.snapshot)
  if (!snapshot) return []

  const observedAt = parseTimestamp(observedAtValue) || now
  return [
    parseTimestamp(stringValue(recordValue(snapshot.primary)?.reset_at)),
    parseTimestamp(stringValue(recordValue(snapshot.secondary)?.reset_at)),
    resetAfterMinutes(snapshot.session_reset_minutes, observedAt),
    resetAfterMinutes(snapshot.weekly_reset_minutes, observedAt)
  ]
}

function recordValue(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : null
}

function stringValue(value: unknown): string | null {
  return typeof value === "string" ? value : null
}

function resetAfterMinutes(value: unknown, observedAt: Date) {
  const minutes = typeof value === "number" ? value : typeof value === "string" ? Number(value) : NaN
  if (!Number.isFinite(minutes)) return null

  return new Date(observedAt.getTime() + minutes * 60_000)
}

function parseTimestamp(value?: string | null) {
  if (!value) return null

  const date = new Date(value)
  return Number.isNaN(date.getTime()) ? null : date
}

function formatRelativeReset(resetAt: Date, t: TFunction, now = new Date()) {
  const remainingMinutes = Math.max(0, Math.ceil((resetAt.getTime() - now.getTime()) / 60_000))
  if (remainingMinutes <= 0) return t("account_settings.duration_less_than_minute")

  const days = Math.floor(remainingMinutes / (24 * 60))
  const hours = Math.floor((remainingMinutes % (24 * 60)) / 60)
  const minutes = remainingMinutes % 60

  if (days > 0) return [durationUnit(days, "day", t), hours > 0 ? durationUnit(hours, "hour", t) : null].filter(Boolean).join(", ")
  if (hours > 0) return [durationUnit(hours, "hour", t), minutes > 0 ? durationUnit(minutes, "minute", t) : null].filter(Boolean).join(", ")
  return durationUnit(minutes, "minute", t)
}

function durationUnit(value: number, unit: "day" | "hour" | "minute", t: TFunction) {
  return t(`account_settings.duration_${unit}`, { count: value })
}
