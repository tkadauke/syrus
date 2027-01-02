import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useActionPublisher } from "@app/pluginSdk"
import { useState } from "react"
import { Button, Card, Checkbox, Input, Notice, Page, Text } from "@app/components/ui"
import { deleteJson, getJson, patchJson, postJson } from "@app/api/client"
import { useT } from "@app/hooks/useT"

type Account = {
  id: number
  provider: string
  revision: string
  display_label: string
  status: string
  granted_scopes: string[]
  read_only: boolean
  acting_modes: string[]
  last_used_at: string | null
  last_success_at: string | null
  last_error_at: string | null
  last_error: string | null
  reauthorize_url: string
  authorization_kind: "oauth" | "personal_token" | "unknown"
}
type Provider = { key: string; display_name: string; scopes: string[]; supports_read_only: boolean; authorization_kind: "oauth" | "personal_token" }
type MemoryStore = { key: string; display_name: string; capabilities: string[] }
type Payload = { action_account: number; accounts: Account[]; providers: Provider[]; memory_stores: MemoryStore[]; selected_memory_store: string | null }

export default function ConnectedAccountsSettings() {
  const { t } = useT("connected_accounts")
  const [tokens, setTokens] = useState<Record<string, string>>({})
  const [labels, setLabels] = useState<Record<string, string>>({})
  const client = useQueryClient()
  const query = useQuery({
    queryKey: ["connected_accounts", "accounts"],
    queryFn: (): Promise<Payload> => getJson("/api/v1/app/connected_accounts/accounts")
  })
  const refresh = () => client.invalidateQueries({ queryKey: ["connected_accounts", "accounts"] })
  const params = new URLSearchParams(window.location.search)
  const action = params.get("action")
  const target = params.get("target")
  const manage = action === "edit" || action === "rotatePersonal"
  const create = action === "connect" || action === "createPersonal"
  const guard = manage ? { action_account: params.get("action_account"), action_revision: params.get("action_revision") } : {}
  function saved({ account }: { account: Account }) {
    if (manage && account.revision && String(account.id) === target) {
      const url = new URL(window.location.href)
      url.searchParams.set("action_revision", account.revision)
      window.history.replaceState(window.history.state, "", url)
    }
    return refresh()
  }
  const toggle = useMutation({
    mutationFn: ({ id, readOnly }: { id: number; readOnly: boolean }) =>
      patchJson<{ account: Account }>(`/api/v1/app/connected_accounts/accounts/${id}`, { ...guard, account: { read_only: readOnly } }),
    onSuccess: saved
  })
  const disconnect = useMutation({
    mutationFn: (id: number) => deleteJson(`/api/v1/app/connected_accounts/accounts/${id}`),
    onSuccess: refresh
  })
  const connectToken = useMutation({
    mutationFn: ({ provider, token, displayLabel }: { provider: string; token: string; displayLabel: string }) =>
      postJson("/api/v1/app/connected_accounts/personal_tokens", { account: { provider, token, display_label: displayLabel } }),
    onSuccess: (_data, values) => {
      setTokens((current) => ({ ...current, [values.provider]: "" }))
      refresh()
    }
  })
  const rotateToken = useMutation({
    mutationFn: ({ id, token }: { id: number; token: string }) =>
      patchJson<{ account: Account }>(`/api/v1/app/connected_accounts/accounts/${id}/personal_token`, { ...guard, account: { token } }),
    onSuccess: (data, values) => {
      setTokens((current) => ({ ...current, [`account-${values.id}`]: "" }))
      return saved(data)
    }
  })
  const selectMemoryStore = useMutation({
    mutationFn: (provider: string) => patchJson("/api/v1/app/connected_accounts/memory_store", { memory_store: { provider } }),
    onSuccess: refresh
  })
  const error = query.error || toggle.error || disconnect.error || connectToken.error || rotateToken.error || selectMemoryStore.error
  const memoryStores = query.data?.memory_stores || []
  const selectedMemoryStore = query.data?.selected_memory_store || null

  const accounts = query.data?.accounts.filter(
    (account) =>
      !create &&
      (!manage ||
        (String(account.id) === target &&
          account.revision === guard.action_revision &&
          String(query.data?.action_account) === guard.action_account &&
          account.status !== "revoked" &&
          query.data?.providers.some(
            (provider) =>
              provider.key === account.provider && (action === "edit" ? provider.supports_read_only : provider.authorization_kind === "personal_token")
          )))
  )
  const providers = query.data?.providers.filter(
    (provider) => !manage && (!create || (provider.key === target && provider.authorization_kind === (action === "connect" ? "oauth" : "personal_token")))
  )
  const selected = manage && accounts?.length === 1 ? accounts[0] : null
  useActionPublisher(selected?.revision ? { current: { type: "connection", id: String(selected.id), revision: selected.revision } } : {})
  const missing = (manage && !selected) || (create && !providers?.length)

  return (
    <Page.Root gutter="responsive" size="narrow">
      <Page.Header>
        <Page.Title>{t("accounts.title")}</Page.Title>
        <Text>{t("accounts.description")}</Text>
      </Page.Header>
      {error && <Notice tone="danger">{error.message}</Notice>}
      {query.isPending && <Notice>{t("accounts.loading")}</Notice>}
      <div className="space-y-4">
        {query.data && missing && <Notice tone="danger">{t("actions.unavailable")}</Notice>}
        {accounts?.map((account) => (
          <Card className="space-y-3 p-4" key={account.id}>
            <div>
              <h2 className="font-semibold text-text-primary">{account.display_label}</h2>
              <Text className="text-sm">{t("accounts.status", { status: t(`accounts.statuses.${account.status}`) })}</Text>
            </div>
            <Text className="text-sm">{t("accounts.scopes", { scopes: account.granted_scopes.join(", ") || t("accounts.none") })}</Text>
            <Text className="text-sm">
              {t("accounts.last_used", { value: account.last_used_at ? new Date(account.last_used_at).toLocaleString() : t("accounts.never") })}
            </Text>
            <Text className="text-sm">
              {t("accounts.last_success", { value: account.last_success_at ? new Date(account.last_success_at).toLocaleString() : t("accounts.never") })}
            </Text>
            {account.last_error && (
              <Notice tone="danger">
                {t("accounts.last_error", {
                  value: account.last_error,
                  time: account.last_error_at ? new Date(account.last_error_at).toLocaleString() : t("accounts.never")
                })}
              </Notice>
            )}
            {action !== "rotatePersonal" && (
              <Checkbox
                checked={account.read_only}
                disabled={toggle.isPending || account.status === "revoked"}
                label={t("accounts.read_only")}
                onChange={(event) => toggle.mutate({ id: account.id, readOnly: event.target.checked })}
              />
            )}
            <div className="flex flex-wrap gap-2">
              {!manage && account.authorization_kind === "oauth" && (
                <a
                  className="rounded-md border border-border px-3 py-2 text-sm font-medium text-text-primary hover:bg-surface-muted"
                  href={account.reauthorize_url}
                >
                  {t("accounts.reauthorize")}
                </a>
              )}
              {action !== "edit" && account.authorization_kind === "personal_token" && (
                <div className="flex flex-wrap gap-2">
                  <Input
                    aria-label={t("accounts.personal_token.rotate_label", { provider: account.display_label })}
                    autoComplete="off"
                    className="rounded-md border border-border bg-surface px-3 py-2 text-sm text-text-primary"
                    onChange={(event) => setTokens((current) => ({ ...current, [`account-${account.id}`]: event.target.value }))}
                    type="password"
                    value={tokens[`account-${account.id}`] || ""}
                  />
                  <Button
                    disabled={rotateToken.isPending || !tokens[`account-${account.id}`]}
                    onClick={() => rotateToken.mutate({ id: account.id, token: tokens[`account-${account.id}`] })}
                    type="button"
                  >
                    {t("accounts.personal_token.rotate")}
                  </Button>
                </div>
              )}
              {!manage && account.status !== "revoked" && (
                <Button disabled={disconnect.isPending} onClick={() => disconnect.mutate(account.id)} variant="danger" type="button">
                  {t("accounts.disconnect")}
                </Button>
              )}
            </div>
          </Card>
        ))}
        {!create && !manage && query.data?.accounts.length === 0 && <Notice>{t("accounts.empty")}</Notice>}
      </div>
      {!create && !manage && memoryStores.length > 0 && (
        <section className="mt-8 space-y-3">
          <h2 className="text-lg font-semibold text-text-primary">{t("memory.title")}</h2>
          <Text>{t("memory.description")}</Text>
          <div className="space-y-3">
            {memoryStores.map((store) => (
              <Card className="space-y-2 p-4" key={store.key}>
                <label className="flex items-center gap-2 font-semibold text-text-primary">
                  <Input
                    checked={selectedMemoryStore === store.key}
                    className="h-4 w-4 px-0"
                    disabled={selectMemoryStore.isPending}
                    fullWidth={false}
                    name="memory-store"
                    onChange={() => selectMemoryStore.mutate(store.key)}
                    type="radio"
                  />
                  {store.display_name}
                </label>
                <Text className="text-sm">
                  {t("memory.supported", { operations: store.capabilities.map((capability) => t(`memory.capabilities.${capability}`)).join(", ") })}
                </Text>
                <Text className="text-sm">
                  {t("memory.unsupported", {
                    operations:
                      unsupportedMemoryCapabilities(store.capabilities)
                        .map((capability) => t(`memory.capabilities.${capability}`))
                        .join(", ") || t("memory.none")
                  })}
                </Text>
              </Card>
            ))}
          </div>
        </section>
      )}
      {!manage && (
        <section className="mt-8 space-y-3">
          <h2 className="text-lg font-semibold text-text-primary">{t("accounts.connect")}</h2>
          <div className="flex flex-wrap gap-2">
            {providers?.map((provider) =>
              provider.authorization_kind === "oauth" ? (
                <a
                  className="rounded-md bg-brand px-3 py-2 text-sm font-medium text-white hover:bg-brand/90"
                  href={`/api/v1/app/connected_accounts/connect/${encodeURIComponent(provider.key)}?scopes=${encodeURIComponent(provider.scopes.join(","))}&read_only=${provider.supports_read_only ? "true" : "false"}`}
                  key={provider.key}
                >
                  {t("accounts.connect_provider", { provider: provider.display_name })}
                </a>
              ) : (
                <Card className="w-full space-y-3 p-4" key={provider.key}>
                  <h3 className="font-semibold text-text-primary">{provider.display_name}</h3>
                  <Text className="text-sm">{t("accounts.personal_token.description")}</Text>
                  <Input
                    aria-label={t("accounts.personal_token.label")}
                    className="w-full rounded-md border border-border bg-surface px-3 py-2 text-sm text-text-primary"
                    onChange={(event) => setLabels((current) => ({ ...current, [provider.key]: event.target.value }))}
                    placeholder={t("accounts.personal_token.label")}
                    value={labels[provider.key] || ""}
                  />
                  <Input
                    aria-label={t("accounts.personal_token.token")}
                    autoComplete="off"
                    className="w-full rounded-md border border-border bg-surface px-3 py-2 text-sm text-text-primary"
                    onChange={(event) => setTokens((current) => ({ ...current, [provider.key]: event.target.value }))}
                    type="password"
                    value={tokens[provider.key] || ""}
                  />
                  <Button
                    disabled={connectToken.isPending || !tokens[provider.key]}
                    onClick={() => connectToken.mutate({ provider: provider.key, token: tokens[provider.key], displayLabel: labels[provider.key] || "" })}
                    type="button"
                  >
                    {t("accounts.connect_provider", { provider: provider.display_name })}
                  </Button>
                </Card>
              )
            )}
          </div>
        </section>
      )}
    </Page.Root>
  )
}

const memoryCapabilities = [
  "prompt_context",
  "chat_context_lines",
  "chat_instructions",
  "selected_review_memories",
  "selective_deletion",
  "user_purge",
  "backup_export",
  "backup_import"
]
function unsupportedMemoryCapabilities(supported: string[]) {
  return memoryCapabilities.filter((capability) => !supported.includes(capability))
}
