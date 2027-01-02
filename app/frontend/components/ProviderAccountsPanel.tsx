import { useUserSetting, useUserSettingPortal } from "./settingsSearch/useSettingDestination"
import { useEffect, useRef, useState, type FormEvent } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import {
  createProviderAccount,
  exchangeClaudeOauth,
  exchangeCodexOauth,
  removeProviderAccount,
  startClaudeOauth,
  startCodexOauth,
  testProviderAccount,
  updateProviderAccount,
  type CredentialsCorePayload,
  type CredentialsPayload,
  type ProviderAccount
} from "../api/credentials"
import { errorMessage } from "../lib/errorMessage"
import { openInNewTab } from "../lib/desktopShell"
import { useT } from "../hooks/useT"
import { Modal } from "./Modal"
import { Form } from "./ui"
import { Surface } from "./ui/Surface"
import { TonePill } from "./StatusPill"

export function ProviderAccountsPanel({ payload, onNotice }: { payload: CredentialsPayload; onNotice: (message: string | null) => void }) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const target = useUserSetting()
  const [adding, setAdding] = useState(false)
  const portal = useUserSettingPortal<HTMLFormElement>(adding)
  const [provider, setProvider] = useState(payload.user.agent_provider)
  const [label, setLabel] = useState("")
  const [secret, setSecret] = useState("")
  const [authenticationKind, setAuthenticationKind] = useState(() =>
    payload.user.agent_provider === "codex"
      ? "api_key"
      : payload.options.provider_account_credential_attributes?.[payload.user.agent_provider]?.find((name) => name !== "codex_auth_mode") || "api_key"
  )
  const [editingAccount, setEditingAccount] = useState<ProviderAccount | null>(null)
  const [oauthStarted, setOauthStarted] = useState(false)
  const [oauthCode, setOauthCode] = useState("")
  const openedDestination = useRef<typeof target>(null)
  const oauthProviders = payload.options.agent_providers.filter((key) => key === "claude" || key === "codex")
  const oauthProvider = oauthProviders.find((key) => key === payload.user.agent_provider) ?? oauthProviders[0]
  useEffect(() => {
    if (openedDestination.current === target) return
    openedDestination.current = target
    if (
      !target ||
      !["subscription-oauth", "subscription-auth_method", "subscription-name", "subscription-credential", "subscription-provider"].includes(target.id)
    )
      return
    setEditingAccount(null)
    setSecret("")
    setOauthCode("")
    setOauthStarted(false)
    if (target.id === "subscription-oauth" && oauthProvider) {
      setProvider(oauthProvider)
      setAuthenticationKind(
        oauthProvider === "codex" ? "chatgpt_login" : payload.options.provider_account_credential_attributes?.[oauthProvider]?.[0] || "api_key"
      )
    } else if (target.id === "subscription-auth_method") {
      setProvider("codex")
      setAuthenticationKind("api_key")
    }
    setAdding(true)
  }, [target, oauthProvider, payload.options.provider_account_credential_attributes])
  const credentialName =
    provider === "codex"
      ? authenticationKind === "chatgpt_login"
        ? "codex_auth_json"
        : "codex_api_key"
      : payload.options.provider_account_credential_attributes?.[provider]?.find((name) => name !== "codex_auth_mode") || ""
  const replaceAccount = (account: ProviderAccount) =>
    queryClient.setQueryData<CredentialsCorePayload>(["credentials"], (current) =>
      current ? { ...current, provider_accounts: (current.provider_accounts || []).map((item) => (item.id === account.id ? account : item)) } : current
    )
  const create = useMutation({
    mutationFn: () =>
      editingAccount
        ? updateProviderAccount(editingAccount.id, { authentication_kind: authenticationKind, credentials: { [credentialName]: secret } })
        : createProviderAccount({
            provider_key: provider,
            label,
            authentication_kind: authenticationKind,
            credentials: { [credentialName]: secret, ...(provider === "codex" ? { codex_auth_mode: authenticationKind } : {}) }
          }),
    onSuccess: ({ provider_account, message }) => {
      if (editingAccount) replaceAccount(provider_account)
      else
        queryClient.setQueryData<CredentialsCorePayload>(["credentials"], (current) =>
          current ? { ...current, provider_accounts: [...(current.provider_accounts || []), provider_account] } : current
        )
      void queryClient.invalidateQueries({ queryKey: ["credential-options"] })
      setAdding(false)
      setEditingAccount(null)
      setLabel("")
      setSecret("")
      onNotice(message)
    }
  })
  const oauthTarget = editingAccount ? { provider_account_id: editingAccount.id } : { provider_account: true, label }
  const oauthStart = useMutation({
    mutationFn: () => (provider === "claude" ? startClaudeOauth(oauthTarget) : startCodexOauth(oauthTarget)),
    onSuccess: ({ authorize_url }) => {
      openInNewTab(authorize_url)
      setOauthStarted(true)
    }
  })
  const oauthExchange = useMutation({
    mutationFn: () => (provider === "claude" ? exchangeClaudeOauth(oauthCode.trim(), oauthTarget) : exchangeCodexOauth(oauthCode.trim(), oauthTarget)),
    onSuccess: ({ provider_account, message }) => {
      if (provider_account) {
        queryClient.setQueryData<CredentialsCorePayload>(["credentials"], (current) => {
          if (!current) return current
          const exists = (current.provider_accounts || []).some((account) => account.id === provider_account.id)
          return {
            ...current,
            provider_accounts: exists
              ? (current.provider_accounts || []).map((account) => (account.id === provider_account.id ? provider_account : account))
              : [...(current.provider_accounts || []), provider_account]
          }
        })
      }
      void queryClient.invalidateQueries({ queryKey: ["credential-options"] })
      setAdding(false)
      setEditingAccount(null)
      setOauthStarted(false)
      setOauthCode("")
      setLabel("")
      onNotice(message || null)
    }
  })
  const update = useMutation({
    mutationFn: ({ id, values }: { id: string; values: Parameters<typeof updateProviderAccount>[1] }) => updateProviderAccount(id, values),
    onSuccess: ({ provider_account, message }) => {
      replaceAccount(provider_account)
      onNotice(message)
    }
  })
  const test = useMutation({
    mutationFn: testProviderAccount,
    onSuccess: ({ provider_account, message }) => {
      replaceAccount(provider_account)
      onNotice(message || null)
    }
  })
  const remove = useMutation({
    mutationFn: removeProviderAccount,
    onSuccess: ({ id, message }) => {
      void queryClient.invalidateQueries({ queryKey: ["credential-options"] })
      queryClient.setQueryData<CredentialsCorePayload>(["credentials"], (current) =>
        current ? { ...current, provider_accounts: (current.provider_accounts || []).filter((account) => account.id !== id) } : current
      )
      onNotice(message)
    }
  })
  const failure = create.error || update.error || test.error || remove.error || oauthStart.error || oauthExchange.error
  const submit = (event: FormEvent) => {
    event.preventDefault()
    create.mutate()
  }
  const closeEditor = () => {
    setAdding(false)
    setEditingAccount(null)
    setLabel("")
    setSecret("")
    setOauthStarted(false)
    setOauthCode("")
  }
  const manualActions = (
    <div className="mt-3 flex flex-wrap justify-end gap-2">
      <button className="rounded border px-3 py-2 text-sm" onClick={closeEditor} type="button">
        {t("provider_accounts.cancel")}
      </button>
      <button
        className="rounded bg-brand px-3 py-2 text-sm text-white disabled:opacity-50"
        disabled={create.isPending || !credentialName || !secret.trim()}
        type="submit"
      >
        {editingAccount ? t("provider_accounts.replace") : t("provider_accounts.connect")}
      </button>
    </div>
  )
  return (
    <Surface data-setting="subscriptions" data-testid="provider-accounts-panel">
      <div className="flex items-center justify-between gap-3">
        <div>
          <h2 className="font-semibold">{t("provider_accounts.title")}</h2>
          <p className="mt-1 text-xs text-text-secondary">{t("provider_accounts.description")}</p>
        </div>
        <button
          className="rounded border px-3 py-2 text-sm"
          onClick={() => {
            setAdding(!adding)
            setEditingAccount(null)
          }}
          type="button"
        >
          {t("provider_accounts.add")}
        </button>
      </div>
      {failure ? (
        <p className="mt-3 text-sm text-danger-text" role="alert">
          {errorMessage(failure, t("provider_accounts.error"))}
        </p>
      ) : null}
      <Modal
        className="w-full max-w-2xl rounded-[var(--radius-panel)] bg-surface p-5 shadow-[var(--shadow-panel)]"
        closeOnBackdropClick={false}
        label={t(editingAccount ? "provider_accounts.replace_title" : "provider_accounts.add_title")}
        onClose={closeEditor}
        open={adding}
      >
        <h3 className="mb-3 font-semibold">{t(editingAccount ? "provider_accounts.replace_title" : "provider_accounts.add_title")}</h3>
        <form ref={portal} className="grid gap-3 sm:grid-cols-3" onSubmit={submit}>
          <Form.Field data-setting="subscription-provider">
            <Form.Label>{t("provider_accounts.provider")}</Form.Label>
            <Form.Select
              disabled={Boolean(editingAccount)}
              onChange={(event) => {
                const next = event.target.value
                setProvider(next)
                setAuthenticationKind(
                  next === "codex"
                    ? "api_key"
                    : payload.options.provider_account_credential_attributes?.[next]?.find((name) => name !== "codex_auth_mode") || "api_key"
                )
              }}
              value={provider}
            >
              {payload.options.agent_providers.map((key) => (
                <option key={key} value={key}>
                  {payload.options.agent_provider_labels?.[key] || key}
                </option>
              ))}
            </Form.Select>
          </Form.Field>
          {provider === "codex" ? (
            <Form.Field data-setting="subscription-auth_method">
              <Form.Label>{t("provider_accounts.auth_method")}</Form.Label>
              <Form.Select onChange={(event) => setAuthenticationKind(event.target.value)} value={authenticationKind}>
                <option value="api_key">{t("provider_accounts.api_key")}</option>
                <option value="chatgpt_login">{t("provider_accounts.chatgpt_login")}</option>
              </Form.Select>
            </Form.Field>
          ) : null}
          {!editingAccount ? (
            <Form.Field data-setting="subscription-name">
              <Form.Label>{t("provider_accounts.name")}</Form.Label>
              <Form.Input
                maxLength={100}
                onChange={(event) => setLabel(event.target.value)}
                placeholder={t("provider_accounts.label_generated")}
                value={label}
              />
            </Form.Field>
          ) : null}
          {provider === "claude" || (provider === "codex" && authenticationKind === "chatgpt_login") ? (
            <div className="space-y-2 sm:col-span-3">
              <button
                className="rounded bg-brand px-3 py-2 text-sm text-white"
                data-setting="subscription-oauth"
                disabled={oauthStart.isPending}
                onClick={() => oauthStart.mutate()}
                type="button"
              >
                {t("provider_accounts.authorize", { provider: payload.options.agent_provider_labels?.[provider] || provider })}
              </button>
              {oauthStarted ? (
                <Form.Field>
                  <Form.Label>{t("provider_accounts.oauth_code")}</Form.Label>
                  <Form.Input autoFocus={target?.id === "subscription-oauth"} onChange={(event) => setOauthCode(event.target.value)} value={oauthCode} />
                  <button
                    className="mt-2 rounded border px-3 py-2 text-sm"
                    disabled={!oauthCode.trim() || oauthExchange.isPending}
                    onClick={() => oauthExchange.mutate()}
                    type="button"
                  >
                    {t("provider_accounts.connect")}
                  </button>
                </Form.Field>
              ) : null}
              <details>
                <summary className="cursor-pointer text-sm">{t("provider_accounts.manual_alternative")}</summary>
                <div className="mt-3">
                  <AccountSecretField secret={secret} setSecret={setSecret} t={t} />
                  {manualActions}
                </div>
              </details>
            </div>
          ) : (
            <div className="sm:col-span-3">
              <AccountSecretField secret={secret} setSecret={setSecret} t={t} />
              {manualActions}
            </div>
          )}
        </form>
      </Modal>
      <div className="mt-4 space-y-3">
        {(payload.provider_accounts || []).map((account, index) => (
          <ProviderAccountRow
            first={index === 0}
            account={account}
            key={account.id}
            onRemove={() => remove.mutate(account.id)}
            onReplace={() => {
              setProvider(account.provider_key)
              setAuthenticationKind(account.authentication_kind)
              setEditingAccount(account)
              setAdding(true)
              setSecret("")
              setOauthStarted(false)
            }}
            onTest={() => test.mutate(account.id)}
            onUpdate={(values) => update.mutate({ id: account.id, values })}
          />
        ))}
      </div>
    </Surface>
  )
}

function AccountSecretField({
  secret,
  setSecret,
  t
}: {
  secret: string
  setSecret: (value: string) => void
  t: (key: string, options?: Record<string, unknown>) => string
}) {
  return (
    <Form.Field data-setting="subscription-credential">
      <Form.Label>{t("provider_accounts.credential")}</Form.Label>
      <Form.Input autoComplete="off" onChange={(event) => setSecret(event.target.value)} required type="password" value={secret} />
    </Form.Field>
  )
}

function ProviderAccountRow({
  first,
  account,
  onRemove,
  onReplace,
  onTest,
  onUpdate
}: {
  first: boolean
  account: ProviderAccount
  onRemove: () => void
  onReplace: () => void
  onTest: () => void
  onUpdate: (values: Parameters<typeof updateProviderAccount>[1]) => void
}) {
  const { t } = useT("settings")
  const target = useUserSetting()
  const [advanced, setAdvanced] = useState(false)
  useEffect(() => {
    if (first && target && ["weight", "threshold", "max_concurrent_runs"].includes(target.id)) setAdvanced(true)
  }, [first, target])
  const [renaming, setRenaming] = useState(false)
  const [draftLabel, setDraftLabel] = useState(account.name)
  const usage = account.availability?.usage
  return (
    <Surface padding="sm" variant="subtle">
      <div className="flex flex-wrap items-center gap-2">
        <strong>{account.name}</strong>
        <TonePill tone={account.enabled ? "green" : "gray"}>{account.enabled ? t("provider_accounts.enabled") : t("provider_accounts.disabled")}</TonePill>
        <span className="text-xs text-text-secondary">{account.availability?.state || t("provider_accounts.unknown")}</span>
      </div>
      {usage ? (
        <p className="mt-2 text-xs text-text-secondary">
          {t("provider_accounts.remaining", { value: usage.remaining_percent ?? t("provider_accounts.unknown") })}
          {usage.windows?.five_hour?.reset_at
            ? ` · ${t("provider_accounts.resets", { value: new Date(usage.windows.five_hour.reset_at).toLocaleString() })}`
            : ""}
        </p>
      ) : null}
      <div className="mt-3 flex flex-wrap gap-2">
        <button className="rounded border px-2 py-1 text-xs" onClick={onTest} type="button">
          {t("provider_accounts.test")}
        </button>
        <button
          data-setting="subscription-enabled"
          className="rounded border px-2 py-1 text-xs"
          onClick={() => onUpdate({ enabled: !account.enabled })}
          type="button"
        >
          {account.enabled ? t("provider_accounts.disable") : t("provider_accounts.enable")}
        </button>
        <button className="rounded border px-2 py-1 text-xs" onClick={onReplace} type="button">
          {t("provider_accounts.replace")}
        </button>
        <button data-setting="subscription-rename" className="rounded border px-2 py-1 text-xs" onClick={() => setRenaming(true)} type="button">
          {t("provider_accounts.rename")}
        </button>
        <button className="rounded border px-2 py-1 text-xs disabled:opacity-50" disabled={!account.removable} onClick={onRemove} type="button">
          {t("provider_accounts.remove")}
        </button>
        <button aria-expanded={advanced} className="rounded border px-2 py-1 text-xs" onClick={() => setAdvanced(!advanced)} type="button">
          {t("provider_accounts.advanced")}
        </button>
      </div>
      {renaming ? (
        <div className="mt-3 flex items-end gap-2">
          <Form.Field className="grow">
            <Form.Label>{t("provider_accounts.name")}</Form.Label>
            <Form.Input autoFocus maxLength={100} onChange={(event) => setDraftLabel(event.target.value)} value={draftLabel} />
          </Form.Field>
          <button
            className="rounded border px-3 py-2 text-sm disabled:opacity-50"
            disabled={!draftLabel.trim()}
            onClick={() => {
              onUpdate({ label: draftLabel.trim() })
              setRenaming(false)
            }}
            type="button"
          >
            {t("provider_accounts.save")}
          </button>
          <button className="rounded border px-3 py-2 text-sm" onClick={() => setRenaming(false)} type="button">
            {t("provider_accounts.cancel")}
          </button>
        </div>
      ) : null}
      {!account.removable ? <p className="mt-2 text-xs text-warning-text">{t("provider_accounts.remove_guard")}</p> : null}
      {advanced ? (
        <div className="mt-3 grid gap-3 sm:grid-cols-2">
          <Form.Field data-setting="weight">
            <Form.Label>{t("provider_accounts.weight")}</Form.Label>
            <Form.Input
              min="0.001"
              onBlur={(event) => onUpdate({ weight: Number(event.target.value) })}
              step="0.001"
              type="number"
              defaultValue={account.weight ?? 1}
            />
          </Form.Field>
          <Form.Field data-setting="threshold">
            <Form.Label>{t("provider_accounts.threshold")}</Form.Label>
            <Form.Input
              max="100"
              min="0"
              onBlur={(event) => onUpdate({ proactive_pause_threshold: Number(event.target.value) })}
              type="number"
              defaultValue={account.proactive_pause_threshold ?? account.effective_proactive_pause_threshold}
            />
          </Form.Field>
          <Form.Field data-setting="max_concurrent_runs">
            <Form.Label>{t("provider_accounts.max_concurrent_runs")}</Form.Label>
            <Form.Input
              min="0"
              onBlur={(event) => onUpdate({ max_concurrent_runs: event.target.value === "" ? null : Number(event.target.value) })}
              placeholder={String(account.effective_max_concurrent_runs)}
              step="1"
              type="number"
              defaultValue={account.max_concurrent_runs ?? ""}
            />
            <Form.HelpText>{t("provider_accounts.max_concurrent_runs_hint")}</Form.HelpText>
          </Form.Field>
        </div>
      ) : null}
    </Surface>
  )
}
