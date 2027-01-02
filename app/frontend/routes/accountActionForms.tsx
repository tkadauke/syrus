import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useState } from "react"
import { useLocation } from "react-router-dom"
import { fetchBootstrap } from "../api/bootstrap"
import { patchJson, postJson } from "../api/client"
import { clearCredential, testGeminiKey, testGithubToken, type CredentialsPayload } from "../api/credentials"
import { fetchSidebarPluginPages } from "../api/sidebarPages"
import { updateSidebarNavOrder } from "../api/sidebarNavOrder"
import { GithubProbeRepository } from "../components/credentials/GithubTokenStep"
import { Button } from "../components/Button"
import { Input } from "../components/Input"
import { Surface } from "../components/ui"
import { useConfirm } from "../hooks/useConfirm"
import { useT } from "../hooks/useT"
import { applySidebarNavOrder, buildSidebarNavItems } from "./appChromeV2/sidebarNav"

export function PreferenceActionForm() {
  const action = new URLSearchParams(useLocation().search).get("action")
  if (action === "timeZone") return <ZoneForm />
  if (action === "reorderSidebar") return <SidebarForm />
  return null
}

function ZoneForm() {
  const { t } = useT("settings")
  const client = useQueryClient()
  const bootstrap = useQuery({ queryKey: ["bootstrap"], queryFn: fetchBootstrap })
  const [draft, setZone] = useState<string>()
  const zone = draft ?? bootstrap.data?.time_zones?.user?.name ?? Intl.DateTimeFormat().resolvedOptions().timeZone
  const save = useMutation({
    mutationFn: () => patchJson("/api/v1/app/user_time_zone", { time_zone: zone, mode: "manual" }),
    onSuccess: () => client.invalidateQueries({ queryKey: ["bootstrap"] })
  })
  if (bootstrap.isError) return <p role="alert">{t("accountActions.unavailable")}</p>
  if (!bootstrap.data) return null
  return (
    <Surface>
      <form
        className="space-y-3"
        onSubmit={(event) => {
          event.preventDefault()
          save.mutate()
        }}
      >
        <label>
          {t("accountActions.timeZone")}
          <Input
            required
            list="account-zones"
            value={zone}
            onChange={(event) => {
              setZone(event.target.value)
              save.reset()
            }}
          />
        </label>
        <datalist id="account-zones">
          {["UTC", ...Intl.supportedValuesOf("timeZone")].map((name) => (
            <option key={name} value={name} />
          ))}
        </datalist>
        <Button disabled={save.isPending} type="submit">
          {t("accountActions.save")}
        </Button>
        {save.isSuccess && <p role="status">{t("accountActions.saved")}</p>}
        {save.isError && <p role="alert">{t("accountActions.invalidZone")}</p>}
      </form>
    </Surface>
  )
}

function SidebarForm() {
  const { t } = useT("settings")
  const client = useQueryClient()
  const bootstrap = useQuery({ queryKey: ["bootstrap"], queryFn: fetchBootstrap })
  const pages = useQuery({ queryKey: ["sidebar", "plugin_pages"], queryFn: fetchSidebarPluginPages })
  const [order, setOrder] = useState<string[]>()
  const save = useMutation({
    mutationFn: updateSidebarNavOrder,
    onSuccess: () => client.invalidateQueries({ queryKey: ["bootstrap"] })
  })
  if (bootstrap.isError || pages.isError) return <p role="alert">{t("accountActions.unavailable")}</p>
  if (!bootstrap.data || !pages.data) return null
  const data = bootstrap.data
  const items = applySidebarNavOrder(
    buildSidebarNavItems(
      {
        featureFlags: data.feature_flags ?? {},
        teamUserCount: data.team_user_count
      },
      pages.data.pages,
      t
    ),
    order ?? data.current_user?.sidebar_nav_order ?? []
  )
  function move(index: number, offset: number) {
    const ids = items.map((item) => item.id)
    ids.splice(index + offset, 0, ...ids.splice(index, 1))
    save.reset()
    setOrder(ids)
  }
  return (
    <Surface className="space-y-3">
      <h2>{t("accountActions.reorderSidebar")}</h2>
      {items.map((item, index) => (
        <div key={item.id} className="flex items-center gap-2">
          <span className="flex-1">{item.label}</span>
          <Button variant="secondary" aria-label={t("accountActions.up", { name: item.label })} disabled={!index} onClick={() => move(index, -1)}>
            ↑
          </Button>
          <Button
            variant="secondary"
            aria-label={t("accountActions.down", { name: item.label })}
            disabled={index === items.length - 1}
            onClick={() => move(index, 1)}
          >
            ↓
          </Button>
        </div>
      ))}
      <Button disabled={!order || save.isPending} onClick={() => save.mutate(items.map((item) => item.id))}>
        {t("accountActions.save")}
      </Button>
      {save.isSuccess && <p role="status">{t("accountActions.saved")}</p>}
      {save.isError && <p role="alert">{t("accountActions.unavailable")}</p>}
    </Surface>
  )
}

export function CredentialActionForm({ payload }: { payload: CredentialsPayload }) {
  const params = new URLSearchParams(useLocation().search)
  const action = params.get("action")
  const target = params.get("target")
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  const client = useQueryClient()
  const [value, setValue] = useState("")
  const [repository, setRepository] = useState("")
  const [needsRepository, setNeedsRepository] = useState(false)
  const account = params.get("action_account") ?? ""
  const revision = params.get("action_revision") ?? ""
  const actions = payload.credential_actions
  const owned = account === String(payload.user.id)
  const test = action === "testGithub" || action === "testGemini"
  const clear = action === "clearCredential"
  const clearLabel = clear ? payload.options.clearable_credentials.find((option) => option.value === target)?.label : undefined
  const submit = useMutation({
    gcTime: 0,
    mutationFn: async () => {
      if (test) {
        const result = action === "testGithub" ? await testGithubToken(value.trim(), repository.trim()) : await testGeminiKey(value.trim(), account)
        if (action === "testGithub" && result.credential_test.details?.needs_repository_probe) return "repository"
        return result.credential_test.ok ? "passed" : "failed"
      }
      if (clear && target) await clearCredential(target, { action_account: account, action_revision: revision })
      else if (action === "createDesktop") await postJson("/api/v1/app/desktop/api_token")
      await client.invalidateQueries({ queryKey: ["credentials"] })
      return "saved"
    },
    onSettled: (result) => {
      setNeedsRepository(result === "repository")
      if (result !== "repository") {
        setValue("")
        setRepository("")
      }
    }
  })
  if (!test && !clear && action !== "createDesktop") return null
  const valid =
    action === "testGithub" ||
    (action === "testGemini" && owned && actions?.test_gemini) ||
    (clearLabel && owned && target && actions?.revision === revision && actions.clearable.includes(target)) ||
    (action === "createDesktop" && !payload.credential_status.api_tokens?.some((token) => token.id === null))
  return (
    <Surface className="space-y-3">
      <h2 className="font-semibold">{t("accountActions." + action)}</h2>
      {action === "createDesktop" && <p>{t("accountActions.desktopDetail")}</p>}
      {submit.isSuccess && submit.data !== "repository" && <p role="status">{t("accountActions." + submit.data)}</p>}
      {submit.isError && <p role="alert">{t("accountActions.unavailable")}</p>}
      {valid ? (
        <form
          className="space-y-3"
          onSubmit={async (event) => {
            event.preventDefault()
            if (clear && !(await confirm({ message: t("accountActions.confirmClear", { name: clearLabel }), destructive: true }))) return
            submit.mutate()
          }}
        >
          {test && (
            <Input
              disabled={submit.isPending}
              type="password"
              aria-label={t("accountActions." + action)}
              autoComplete="off"
              required
              value={value}
              onChange={(event) => {
                setNeedsRepository(false)
                setRepository("")
                setValue(event.target.value)
                submit.reset()
              }}
            />
          )}
          {needsRepository && <GithubProbeRepository value={repository} onChange={setRepository} />}
          <Button
            type="submit"
            variant={clear ? "danger" : "primary"}
            disabled={submit.isPending || (test && !value.trim()) || (needsRepository && !repository.trim())}
          >
            {clear ? t("accountActions.clearNamedCredential", { name: clearLabel }) : t("accountActions." + action)}
          </Button>
        </form>
      ) : (
        !submit.isSuccess && <p role="alert">{t("accountActions.unavailable")}</p>
      )}
      {dialog}
    </Surface>
  )
}
