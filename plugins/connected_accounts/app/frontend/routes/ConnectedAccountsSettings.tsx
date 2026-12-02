import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useState } from "react"
import { Button, Card, Checkbox, Input, Notice, Page, Text } from "@app/components/ui"
import { deleteJson, getJson, patchJson, postJson } from "@app/api/client"
import { useT } from "@app/hooks/useT"

type Account = {
  id: number
  provider: string
  display_label: string
  status: string
  granted_scopes: string[]
  read_only: boolean
  acting_modes: string[]
  last_used_at: string | null
  reauthorize_url: string
  authorization_kind: "oauth" | "personal_token" | "unknown"
}
type Provider = { key: string; display_name: string; scopes: string[]; supports_read_only: boolean; authorization_kind: "oauth" | "personal_token" }
type Payload = { accounts: Account[]; providers: Provider[] }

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
  const toggle = useMutation({
    mutationFn: ({ id, readOnly }: { id: number; readOnly: boolean }) =>
      patchJson(`/api/v1/app/connected_accounts/accounts/${id}`, { account: { read_only: readOnly } }),
    onSuccess: refresh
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
      patchJson(`/api/v1/app/connected_accounts/accounts/${id}/personal_token`, { account: { token } }),
    onSuccess: (_data, values) => {
      setTokens((current) => ({ ...current, [`account-${values.id}`]: "" }))
      refresh()
    }
  })
  const error = query.error || toggle.error || disconnect.error || connectToken.error || rotateToken.error

  return (
    <Page.Root gutter="responsive" size="narrow">
      <Page.Header>
        <Page.Title>{t("accounts.title")}</Page.Title>
        <Text>{t("accounts.description")}</Text>
      </Page.Header>
      {error && <Notice tone="danger">{error.message}</Notice>}
      {query.isPending && <Notice>{t("accounts.loading")}</Notice>}
      <div className="space-y-4">
        {query.data?.accounts.map((account) => (
          <Card className="space-y-3 p-4" key={account.id}>
            <div>
              <h2 className="font-semibold text-text-primary">{account.display_label}</h2>
              <Text className="text-sm">{t("accounts.status", { status: t(`accounts.statuses.${account.status}`) })}</Text>
            </div>
            <Text className="text-sm">{t("accounts.scopes", { scopes: account.granted_scopes.join(", ") || t("accounts.none") })}</Text>
            <Text className="text-sm">
              {t("accounts.last_used", { value: account.last_used_at ? new Date(account.last_used_at).toLocaleString() : t("accounts.never") })}
            </Text>
            <Checkbox
              checked={account.read_only}
              disabled={toggle.isPending || account.status === "revoked"}
              label={t("accounts.read_only")}
              onChange={(event) => toggle.mutate({ id: account.id, readOnly: event.target.checked })}
            />
            <div className="flex flex-wrap gap-2">
              {account.authorization_kind === "oauth" && (
                <a
                  className="rounded-md border border-border px-3 py-2 text-sm font-medium text-text-primary hover:bg-surface-muted"
                  href={account.reauthorize_url}
                >
                  {t("accounts.reauthorize")}
                </a>
              )}
              {account.authorization_kind === "personal_token" && (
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
              {account.status !== "revoked" && (
                <Button disabled={disconnect.isPending} onClick={() => disconnect.mutate(account.id)} variant="danger" type="button">
                  {t("accounts.disconnect")}
                </Button>
              )}
            </div>
          </Card>
        ))}
        {query.data?.accounts.length === 0 && <Notice>{t("accounts.empty")}</Notice>}
      </div>
      <section className="mt-8 space-y-3">
        <h2 className="text-lg font-semibold text-text-primary">{t("accounts.connect")}</h2>
        <div className="flex flex-wrap gap-2">
          {query.data?.providers.map((provider) =>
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
    </Page.Root>
  )
}
