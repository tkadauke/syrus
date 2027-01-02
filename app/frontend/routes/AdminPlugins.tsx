import { useActionPublisher } from "../actions/ActionScope"
import { ReleaseOperation } from "./ReleaseOperation"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { SectionHeading } from "../components/Heading"
import { type ReactNode, useState, useCallback } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import {
  disableAdminPlugin,
  clearAdminPluginQuarantine,
  enableBetaModeForInstance,
  enableAdminPlugin,
  fetchAdminPlugin,
  fetchAdminPlugins,
  fetchPluginInstaller,
  fetchPluginRegistryCatalog,
  fetchPluginRegistries,
  pluginHandoff,
  createPluginRegistry,
  updatePluginRegistry,
  removePluginRegistry,
  stagePluginArchive,
  stagePluginRemoval,
  stageStoredPluginRelease,
  confirmPluginChange,
  discardPluginChange,
  publishPluginChanges,
  deletePluginRelease,
  stageUploadedPluginRelease,
  type PluginInstallerChange,
  applyPluginChanges,
  type AdminPlugin,
  type AdminPluginCapability,
  type AdminPluginDisableConfirmation,
  type AdminPluginExtensionPoint,
  type AdminPluginExperimentalBlock,
  type AdminPluginTogglePayload,
  type AdminPluginsPayload
} from "../api/adminPlugins"
import { AdminFiltersLayout } from "../components/AdminFiltersLayout"
import { Button, buttonClasses } from "../components/Button"
import { FilterBar, filterTreeFromPayload, topFilterChildren } from "../components/FilterBar"
import { usePageTitle } from "../hooks/usePageTitle"
import { useT } from "../hooks/useT"
import { ApiError } from "../api/client"
import { errorMessage } from "../lib/errorMessage"
import { Markdown } from "../lib/Markdown"
import * as pageReload from "../lib/pageReload"
import { routePrefix, withRoutePrefix } from "../lib/routing"
import { DataTable, Input, Page, Select, Surface } from "../components/ui"
import { PluginConfigHistory, PluginConfigSection } from "./PluginConfigSection"
import { UnderlineTabs } from "../components/Tabs"

type PluginsTab = "bundled" | "external" | "convergence"

// Attach only to the requested control. A target that disappears while the
// installer is loading must never shift focus to the next row.
function usePluginActionFocus() {
  const { search } = useLocation()
  const params = new URLSearchParams(search)
  const command = params.get("releaseAction")
  const id = params.get("id")
  const focus = useCallback((node: HTMLElement | null) => {
    node?.scrollIntoView?.({ block: "center" })
    node?.focus()
  }, [])
  return (key: string, target?: number | null) => (command === key && id === (target?.toString() ?? null) ? focus : undefined)
}

export function AdminPlugins() {
  const { t } = useT("admin")
  usePageTitle(t("page_title_plugins"))
  const location = useLocation()
  const [activeTab, setActiveTab] = useState<PluginsTab>(new URLSearchParams(location.search).has("releaseAction") ? "external" : "bundled")

  const plugins = useQuery({
    queryKey: ["admin", "plugins", location.search],
    queryFn: () => fetchAdminPlugins(location.search),
    placeholderData: (previousData) => previousData
  })

  const isFiltered = plugins.isSuccess && topFilterChildren(filterTreeFromPayload(plugins.data.filter)).length > 0

  return (
    <Page.Root aria-label={t("plugins.aria_plugins")} gutter="responsive">
      <Page.Header className="block border-b border-gray-200 pb-4 dark:border-gray-700">
        <Page.HeadingGroup>
          <p className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("section_label")}</p>
          <Page.Title className="mt-1">{t("plugins.heading")}</Page.Title>
        </Page.HeadingGroup>
      </Page.Header>

      <ReleaseOperation plugin />
      <UnderlineTabs
        activeKey={activeTab}
        ariaLabel={t("plugins.tabs_aria")}
        items={
          [
            { key: "bundled", label: t("plugins.tabs.bundled") },
            { key: "external", label: t("plugins.tabs.external") },
            { key: "convergence", label: t("plugins.tabs.convergence") }
          ] satisfies { key: PluginsTab; label: string }[]
        }
        onSelect={setActiveTab}
      />

      <div hidden={activeTab !== "external"}>
        <PluginInstallerPanel key={location.search} />
      </div>

      <div hidden={activeTab !== "convergence"}>
        <PluginConvergencePanel data={plugins.data?.convergence} loading={plugins.isPending} />
      </div>

      <div hidden={activeTab !== "bundled"}>
        <div className="space-y-4">
          {plugins.data?.recovery && (plugins.data.recovery.safe_mode || Object.keys(plugins.data.recovery.quarantines).length > 0) ? (
            <Surface role="alert">
              <SectionHeading>{t("plugins.recovery_active")}</SectionHeading>
              <p className="mt-2 text-sm text-text-secondary">
                {t("plugins.recovery_active_body", {
                  mode: plugins.data.recovery.safe_mode || t("plugins.none"),
                  count: Object.keys(plugins.data.recovery.quarantines).length
                })}
              </p>
            </Surface>
          ) : null}

          {plugins.isPending ? <PanelMessage>{t("plugins.loading")}</PanelMessage> : null}
          {plugins.isError ? <PanelMessage tone="error">{errorMessage(plugins.error, t("plugins.error_load"))}</PanelMessage> : null}
          {plugins.isSuccess ? (
            <AdminFiltersLayout
              filterBar={
                <FilterBar
                  filter={plugins.data.filter}
                  filterSchema={plugins.data.controls?.filter_schema || []}
                  pathname={location.pathname}
                  search={location.search}
                />
              }
            >
              <PluginsView betaModeEnabled={plugins.data.beta_mode_enabled === true} isFiltered={isFiltered} plugins={plugins.data.plugins} />
            </AdminFiltersLayout>
          ) : null}
        </div>
      </div>
    </Page.Root>
  )
}

function PluginInstallerPanel() {
  const actionFocus = usePluginActionFocus()
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const [file, setFile] = useState<File | null>(null)
  const [fileInputKey, setFileInputKey] = useState(0)
  const [catalogTerm, setCatalogTerm] = useState("")
  const [catalogRegistry, setCatalogRegistry] = useState("")
  const locationSearch = useLocation().search
  const handoff = pluginHandoff(locationSearch, ["confirmChanges", "deleteRelease"])
  const navigate = useNavigate()
  const installer = useQuery({
    queryKey: handoff ? ["admin", "plugin-installer", handoff.query] : ["admin", "plugin-installer"],
    queryFn: () => fetchPluginInstaller(handoff?.query),
    ...(handoff && { retry: false, gcTime: 0, refetchOnWindowFocus: false })
  })
  const catalog = useQuery({
    enabled: !handoff,
    queryKey: ["admin", "plugin-registry", catalogTerm, catalogRegistry],
    queryFn: () => fetchPluginRegistryCatalog(catalogTerm, catalogRegistry)
  })
  const catalogOverview = useQuery({ enabled: !handoff, queryKey: ["admin", "plugin-registry-overview"], queryFn: () => fetchPluginRegistryCatalog() })
  const [notice, setNotice] = useState("")
  const [deleting, setDeleting] = useState<number | null>(null)
  const mutation = useMutation({
    mutationFn: async (action: { run: () => Promise<unknown>; change?: never } | { change: PluginInstallerChange }) => {
      if (action.change) return confirmPluginChange(action.change.id, handoff?.query)
      await action.run()
    },
    onMutate: () => {
      setNotice("")
      setDeleting(null)
    },
    onSettled: async (confirmation, error, { change }) => {
      if (handoff) {
        void queryClient.invalidateQueries({ queryKey: ["admin", "plugin-installer"], exact: true })
        void queryClient.invalidateQueries({ queryKey: ["admin", "plugins"] })
        if (change && (confirmation?.error || (error instanceof ApiError && error.code === "plugin_change_saved"))) {
          const outcome = t(`plugins.installer.saved.${change.action}`, { name: change.name, version: change.version })
          setNotice(t("plugins.installer.saved_error", { outcome, message: confirmation?.error?.message ?? errorMessage(error, t("plugins.installer.error")) }))
        }
        return
      }
      const result = await installer.refetch()
      void queryClient.invalidateQueries({ queryKey: ["admin", "plugins"] })
      if (!error && !confirmation?.error) return

      const message = confirmation?.error?.message ?? errorMessage(error, t("plugins.installer.error"))
      const data = result.isSuccess ? result.data : undefined
      const installed = data?.installations.find((item) => item.name === change?.name)
      const saved =
        change &&
        data &&
        !data.pending_changes.some((item) => item.id === change.id) &&
        (change.action === "remove"
          ? !installed
          : installed && installed.version === change.version && (!change.release_id || installed.release_id === change.release_id))
      if (change && (confirmation?.error || saved || (error instanceof ApiError && error.code === "plugin_change_saved"))) {
        const outcome = t(`plugins.installer.saved.${change.action}`, { name: change.name, version: change.version })
        setNotice(t(data?.publication === "unpublished" ? "plugins.installer.publish_failed" : "plugins.installer.saved_error", { outcome, message }))
      } else {
        setNotice(message)
      }
    }
  })
  const busy = mutation.isPending
  const run = (action: () => Promise<unknown>) => mutation.mutate({ run: action })
  const pending = installer.data?.pending_changes ?? []
  const releases = installer.data?.available_releases?.filter((release) => !pending.some((change) => change.release_id === release.id)) ?? []
  const applying = new URLSearchParams(locationSearch).get("releaseAction") === "applyState"
  const unpublished = installer.data?.publication === "unpublished"
  const selectedChanges = handoff ? pending.filter((row) => handoff.command === "confirmChanges" && String(row.id) === handoff.id) : pending
  const selectedReleases = handoff ? releases.filter((row) => handoff.command === "deleteRelease" && String(row.id) === handoff.id) : releases
  const changeCards = selectedChanges.map((change) => (
    <div
      ref={actionFocus("confirmChanges", change.id)}
      tabIndex={-1}
      className="mt-4 rounded border border-border p-3 focus:ring-2 focus:ring-brand"
      key={change.id}
    >
      <div className="flex flex-wrap items-center gap-2">
        <strong>
          {change.name} {change.version}
        </strong>
        {change.trust_label && <span className="text-sm">{t(`plugins.trust_labels.${change.trust_label}`)}</span>}
      </div>
      <CapabilityChanges change={change} />
      <p className="mt-2 text-sm text-warning">{t("plugins.installer.disclosure")}</p>
      <div className="mt-3 flex flex-wrap gap-2">
        <Button disabled={busy} variant={change.action === "remove" ? "danger" : "primary"} onClick={() => mutation.mutate({ change })}>
          {t(`plugins.installer.actions.${change.action}`, { name: change.name, version: change.version })}
        </Button>
        {!handoff && (
          <Button disabled={busy} variant="secondary" onClick={() => run(() => discardPluginChange(change.id))}>
            {t("plugins.installer.discard", { name: change.name })}
          </Button>
        )}
      </div>
    </div>
  ))
  const releaseCards = selectedReleases.length ? (
    <div className="mt-4 space-y-2">
      <SectionHeading>{t("plugins.installer.stored_releases")}</SectionHeading>
      {selectedReleases.map((release) => (
        <div className="flex flex-wrap items-center gap-2 text-sm" key={release.id}>
          <span className="mr-auto">
            {release.name} {release.version} · {t(`plugins.installer.sources.${release.source}`)} · {t(`plugins.trust_labels.${release.trust_label}`)} ·{" "}
            {release.digest?.slice(0, 12)}
          </span>
          {!handoff && (
            <Button
              variant="secondary"
              disabled={busy || pending.some((change) => change.name === release.name)}
              onClick={() => run(() => stageUploadedPluginRelease(release.id))}
            >
              {t("plugins.installer.restore", release)}
            </Button>
          )}
          <Button
            variant="danger"
            ref={actionFocus("deleteRelease", release.id)}
            disabled={busy || installer.data?.publication !== "published"}
            onClick={() => (deleting === release.id ? run(() => deletePluginRelease(release.id, handoff?.query)) : setDeleting(release.id))}
          >
            {t(deleting === release.id ? "plugins.installer.confirm_delete" : "plugins.installer.delete", release)}
          </Button>
          {deleting === release.id && (
            <Button variant="secondary" onClick={() => setDeleting(null)}>
              {t("plugins.installer.cancel")}
            </Button>
          )}
        </div>
      ))}
    </div>
  ) : null
  if (handoff) {
    const error = installer.error ?? mutation.error
    const missing = !selectedChanges.length && !selectedReleases.length
    const expired = missing || (handoff.command === "deleteRelease" && installer.data?.publication !== "published")
    return (
      <Surface aria-label={t("plugins.installer.aria")} role="region">
        <SectionHeading>{t("releaseActions." + handoff.command)}</SectionHeading>
        {notice ? (
          <p role="alert">{notice}</p>
        ) : mutation.isSuccess ? (
          <p role="status">{t("releaseActions.completed")}</p>
        ) : installer.isFetching ? (
          <p>{t("loading")}</p>
        ) : error || expired ? (
          <p role="alert">{errorMessage(error, t("releaseActions.staleSelection"))}</p>
        ) : (
          <>
            {changeCards}
            {releaseCards}
          </>
        )}
        <Button className="mt-3" variant="secondary" disabled={busy} onClick={() => navigate({ search: "" }, { replace: true })}>
          {t("releaseActions.close")}
        </Button>
      </Surface>
    )
  }

  return (
    <Surface aria-label={t("plugins.installer.aria")} role="region">
      <SectionHeading>{t("plugins.installer.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("plugins.installer.body")}</p>
      <p className="mt-2 text-sm text-text-secondary">{t("plugins.installer.trust")}</p>
      <div className="mt-4 border-t border-border pt-4">
        <PluginRegistriesPanel key={locationSearch} />
      </div>
      <div className="mt-4 border-t border-border pt-4">
        <SectionHeading>{t("plugins.registry.heading")}</SectionHeading>
        {!catalog.data?.configured && !catalog.isPending ? <p className="mt-2 text-sm text-text-secondary">{t("plugins.registry.unconfigured")}</p> : null}
        {catalog.data?.configured ? (
          <>
            <Input
              aria-label={t("plugins.registry.search")}
              className="mt-2"
              onChange={(event) => setCatalogTerm(event.target.value)}
              placeholder={t("plugins.registry.search")}
              type="search"
              value={catalogTerm}
            />
            <label className="mt-2 block text-sm">
              {t("plugins.registry.filter")}
              <Select className="ml-2 inline-block" fullWidth={false} onChange={(event) => setCatalogRegistry(event.target.value)} value={catalogRegistry}>
                <option value="">{t("plugins.registry.all")}</option>
                {Array.from(new Set((catalogOverview.data?.entries || catalog.data.entries).map((entry) => entry.registry_name))).map((name) => (
                  <option key={name} value={name}>
                    {name}
                  </option>
                ))}
              </Select>
            </label>
            {Object.entries(catalog.data.errors || {}).map(([name, message]) => (
              <p className="mt-2 text-sm text-danger" key={name}>
                {t("plugins.registry.source_error", { name, message })}
              </p>
            ))}
            {(catalog.data.stale_registries || []).map((name) => (
              <p className="mt-2 text-sm text-warning" key={name}>
                {t("plugins.registry.source_stale", { name })}
              </p>
            ))}
            <div className="mt-3 space-y-2">
              {catalog.data.entries.map((entry) => (
                <div className="rounded border border-border p-3" key={entry.registry_name + "-" + entry.name + "-" + entry.version}>
                  <div className="flex flex-wrap items-center gap-2">
                    <strong>{entry.name}</strong>
                    <span>{entry.version}</span>
                    <span className="rounded-full bg-surface-secondary px-2 py-0.5 text-xs">{t(`plugins.trust_labels.${entry.trust_label}`)}</span>
                    <span className="rounded-full bg-surface-secondary px-2 py-0.5 text-xs">{t("plugins.registry.source", { name: entry.registry_name })}</span>
                  </div>
                  <p className="mt-1 text-sm text-text-secondary">{entry.description}</p>
                  <Button
                    className="mt-2"
                    disabled={busy}
                    onClick={() => run(() => stageStoredPluginRelease(entry.name, entry.version, entry.registry_id?.toString() || entry.registry_name))}
                  >
                    {t("plugins.registry.install")}
                  </Button>
                </div>
              ))}
              {catalog.data.entries.length === 0 && !catalog.data.error ? <p className="text-sm text-text-secondary">{t("plugins.registry.empty")}</p> : null}
            </div>
          </>
        ) : null}
      </div>
      <form
        className="mt-3 flex flex-wrap items-center gap-2"
        onSubmit={(event) => {
          event.preventDefault()
          if (file)
            run(async () => {
              await stagePluginArchive(file)
              setFile(null)
              setFileInputKey((key) => key + 1)
            })
        }}
      >
        <Input
          aria-label={t("plugins.installer.archive")}
          accept=".gz,.tgz,.tar.gz"
          key={fileInputKey}
          onChange={(event) => setFile(event.target.files?.[0] || null)}
          type="file"
        />
        <Button disabled={!file || busy} type="submit">
          {t("plugins.installer.stage")}
        </Button>
      </form>
      {notice && (
        <p role="alert" className="mt-2 text-sm text-danger [overflow-wrap:anywhere]">
          {notice}
        </p>
      )}
      {installer.isError && (
        <p role="alert" className="mt-2 text-sm text-danger [overflow-wrap:anywhere]">
          {errorMessage(installer.error, t("plugins.error_load"))}
        </p>
      )}
      {installer.data?.publication === "unknown" && <p role="alert">{t("plugins.installer.health.unknown")}</p>}
      {unpublished || installer.data?.apply_required ? (
        <div className="mt-3 rounded border border-warning p-3">
          <p className="text-sm">{t(unpublished ? "plugins.installer.unpublished" : "plugins.installer.restart_required")}</p>
          <Button
            ref={actionFocus(unpublished ? "publishRelease" : applying ? "applyState" : "applyRelease")}
            className="mt-2"
            disabled={busy}
            onClick={() => run(unpublished ? publishPluginChanges : () => applyPluginChanges(installer.data!.revision))}
          >
            {t(unpublished ? "plugins.installer.publish" : "plugins.installer.apply")}
          </Button>
        </div>
      ) : null}
      {changeCards}
      {installer.data?.installations?.length ? (
        <div className="mt-4 space-y-2">
          <SectionHeading>{t("plugins.installer.installed")}</SectionHeading>
          {installer.data.installations.map((item) => (
            <div className="flex flex-wrap items-center justify-between gap-2 text-sm" key={item.name}>
              <div>
                <strong>
                  {item.name} {item.version}
                </strong>{" "}
                · {t(`plugins.installer.sources.${item.source}`)} · {t(`plugins.trust_labels.${item.trust_label}`)}
                <p>{t(`plugins.installer.health.${item.health}`)}</p>
              </div>
              <Button
                variant="secondary"
                disabled={busy || pending.some((change) => change.name === item.name)}
                onClick={() => run(() => stagePluginRemoval(item.name))}
              >
                {t("plugins.installer.remove", { name: item.name })}
              </Button>
            </div>
          ))}
        </div>
      ) : null}
      {releaseCards}
    </Surface>
  )
}

function CapabilityChanges({ change }: { change: PluginInstallerChange }) {
  const { t } = useT("admin")
  const entries = Object.entries(change.capability_diff)
  if (!entries.some(([, diff]) => diff.added.length || diff.removed.length)) {
    return <p className="mt-2 text-sm">{t("plugins.installer.unchanged")}</p>
  }
  return (["added", "removed"] as const).map((side) => {
    const groups = entries.filter(([, diff]) => diff[side].length)
    if (!groups.length) return null
    return (
      <div className="mt-2 text-sm" key={side}>
        <p className="font-medium">{t(`plugins.installer.${side}`)}</p>
        <ul className="list-disc space-y-1 pl-5 text-text-secondary [overflow-wrap:anywhere]">
          {groups.map(([key, diff]) => (
            <li key={key}>
              {t(`plugins.installer.groups.${key}`, { defaultValue: key.replaceAll("_", " ") })} · {diff[side].join(", ")}
            </li>
          ))}
        </ul>
      </div>
    )
  })
}

function PluginRegistriesPanel() {
  const actionFocus = usePluginActionFocus()
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const [url, setUrl] = useState("")
  const [name, setName] = useState("")
  const [confirming, setConfirming] = useState(false)
  const handoff = pluginHandoff(useLocation().search, ["editRegistry", "removeRegistry"])
  const navigate = useNavigate()
  const close = () => navigate({ search: "" }, { replace: true })
  const registries = useQuery({
    queryKey: ["admin", "plugin-registries", handoff?.query],
    queryFn: () => fetchPluginRegistries(handoff?.query),
    retry: false,
    gcTime: handoff ? 0 : undefined
  })
  const catalog = useQuery({ queryKey: ["admin", "plugin-registry-overview"], queryFn: () => fetchPluginRegistryCatalog() })
  const refresh = () => {
    void queryClient.invalidateQueries({ queryKey: ["admin", "plugin-registries"] })
    void queryClient.invalidateQueries({ queryKey: ["admin", "plugin-registry"] })
    void queryClient.invalidateQueries({ queryKey: ["admin", "plugin-registry-overview"] })
  }
  const add = useMutation({
    mutationFn: createPluginRegistry,
    onSuccess: () => {
      setUrl("")
      setName("")
      setConfirming(false)
      refresh()
    }
  })
  const saved = () => {
    if (handoff) close()
    refresh()
  }
  const toggle = useMutation({
    mutationFn: ({ id, enabled }: { id: number; enabled: boolean }) => updatePluginRegistry(id, enabled, handoff?.query),
    onSuccess: saved
  })
  const remove = useMutation({ mutationFn: (id: number) => removePluginRegistry(id, handoff?.query), onSuccess: saved })
  const error = registries.error ?? toggle.error ?? remove.error
  if (handoff && (error || registries.isFetching || !registries.data?.registries.length)) {
    return (
      <section aria-label={t("plugins.registries.aria")}>
        {registries.isFetching ? <p>{t("plugins.registries.loading")}</p> : <p role="alert">{errorMessage(error, t("releaseActions.staleRegistry"))}</p>}
        <Button variant="secondary" onClick={close}>
          {t("releaseActions.close")}
        </Button>
      </section>
    )
  }

  return (
    <section aria-label={t("plugins.registries.aria")}>
      <SectionHeading>{t("plugins.registries.heading")}</SectionHeading>
      {registries.isPending ? <p className="mt-2 text-sm text-text-secondary">{t("plugins.registries.loading")}</p> : null}
      <div className="mt-3 space-y-2">
        {registries.data?.registries?.map((registry) => (
          <div className="rounded border border-border p-3" key={`${registry.id}-${registry.url}`}>
            <div className="flex flex-wrap items-center gap-2">
              <strong>{registry.name}</strong>
              {registry.canonical ? <span className="rounded-full bg-surface-secondary px-2 py-0.5 text-xs">{t("plugins.registries.canonical")}</span> : null}
              {registry.read_only ? <span className="rounded-full bg-surface-secondary px-2 py-0.5 text-xs">{t("plugins.registries.read_only")}</span> : null}
              <span className="text-xs text-text-secondary">{registry.enabled ? t("plugins.registries.enabled") : t("plugins.registries.disabled")}</span>
            </div>
            <p className="mt-1 break-all text-sm text-text-secondary">{registry.url}</p>
            <p className="mt-1 text-xs text-text-secondary">
              {t("plugins.registries.details", {
                count: catalog.data?.entries.filter((entry) => entry.registry_name === registry.name).length ?? registry.entry_count,
                time: registry.last_refresh_at ? new Date(registry.last_refresh_at).toLocaleString() : t("plugins.registries.never")
              })}
            </p>
            {registry.stale || catalog.data?.stale_registries?.includes(registry.name) ? (
              <p className="mt-1 text-sm text-warning">{t("plugins.registries.stale")}</p>
            ) : null}
            {registry.error || catalog.data?.errors?.[registry.name] ? (
              <p className="mt-1 text-sm text-danger">{registry.error || catalog.data?.errors[registry.name]}</p>
            ) : null}
            {!registry.read_only && registry.id !== null ? (
              <div className="mt-2 flex gap-2">
                {handoff?.command !== "removeRegistry" && (
                  <Button
                    ref={actionFocus("editRegistry", registry.id)}
                    disabled={toggle.isPending}
                    onClick={() => toggle.mutate({ id: registry.id!, enabled: !registry.enabled })}
                  >
                    {registry.enabled ? t("plugins.registries.disable") : t("plugins.registries.enable")}
                  </Button>
                )}
                {handoff?.command !== "editRegistry" && !registry.canonical ? (
                  <Button ref={actionFocus("removeRegistry", registry.id)} disabled={remove.isPending} onClick={() => remove.mutate(registry.id!)}>
                    {t("plugins.registries.remove")}
                  </Button>
                ) : null}
              </div>
            ) : null}
          </div>
        ))}
      </div>
      {handoff ? (
        <Button variant="secondary" onClick={close}>
          {t("plugins.installer.cancel")}
        </Button>
      ) : (
        <form
          className="mt-4 space-y-2"
          onSubmit={(event) => {
            event.preventDefault()
            if (confirming) add.mutate({ name: name || `registry-${new URL(url).hostname.toLowerCase().replace(/[^a-z0-9]+/g, "-")}`, url })
            else setConfirming(true)
          }}
        >
          <Input
            ref={actionFocus("addRegistry")}
            aria-label={t("plugins.registries.url")}
            onChange={(event) => {
              setUrl(event.target.value)
              setConfirming(false)
            }}
            placeholder={t("plugins.registries.url")}
            required
            type="url"
            value={url}
          />
          <Input
            aria-label={t("plugins.registries.name")}
            onChange={(event) => {
              setName(event.target.value)
              setConfirming(false)
            }}
            pattern="[a-z][a-z0-9_-]*"
            placeholder={t("plugins.registries.name")}
            value={name}
          />
          {confirming ? (
            <div className="rounded border border-warning p-3 text-sm">
              <p>{t("plugins.registries.trust_disclosure")}</p>
              <p className="mt-2">{t("plugins.installer.disclosure")}</p>
            </div>
          ) : null}
          {add.isError ? <p className="text-sm text-danger">{errorMessage(add.error, t("plugins.registries.add_error"))}</p> : null}
          <Button disabled={add.isPending} type="submit">
            {confirming ? t("plugins.registries.confirm_add") : t("plugins.registries.add")}
          </Button>
        </form>
      )}
    </section>
  )
}

function PluginConvergencePanel({ data, loading }: { data?: import("../api/adminPlugins").PluginConvergencePayload; loading: boolean }) {
  const { t } = useT("admin")
  return (
    <Surface aria-label={t("plugins.convergence_aria")} role="region">
      <div className="flex flex-wrap items-baseline justify-between gap-2">
        <SectionHeading>{t("plugins.convergence_heading")}</SectionHeading>
        {data ? <span className="text-xs text-text-secondary">{t("plugins.desired_revision", { revision: data.desired_revision })}</span> : null}
      </div>
      {loading ? <p className="mt-3 text-sm text-text-secondary">{t("plugins.convergence_loading")}</p> : null}
      {data && data.processes.length === 0 ? <p className="mt-3 text-sm text-text-secondary">{t("plugins.no_processes")}</p> : null}
      {data && data.processes.length > 0 ? (
        <div className="mt-3">
          <DataTable.Root density="compact">
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("plugins.process")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("plugins.convergence_state")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("plugins.running_revision")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("plugins.running_plugins")}</DataTable.HeadCell>
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {data.processes.map((process) => (
                <DataTable.Row className={process.diverged_too_long ? "bg-danger/5" : ""} key={`${process.role}-${process.hostname}`}>
                  <DataTable.Cell>
                    <span className="font-medium">{process.role}</span>
                    <br />
                    <span className="font-mono text-xs text-text-secondary">{process.hostname}</span>
                  </DataTable.Cell>
                  <DataTable.Cell>
                    <span className="rounded bg-gray-100 px-2 py-1 text-xs dark:bg-gray-800">{t(`plugins.convergence_states.${process.state}`)}</span>
                    {process.sync_error ? (
                      <p className="mt-1 break-words text-xs text-danger">{t("plugins.sync_error", { error: process.sync_error })}</p>
                    ) : null}
                    {process.diverged_too_long ? <p className="mt-1 text-xs text-danger">{t("plugins.diverged_too_long")}</p> : null}
                  </DataTable.Cell>
                  <DataTable.Cell className="font-mono">{process.running_revision ?? "—"}</DataTable.Cell>
                  <DataTable.Cell>
                    <ul className="space-y-1">
                      {process.plugins.map((plugin) => (
                        <li key={plugin.name}>
                          <span className="font-mono">{plugin.name}</span> {plugin.running_version ?? "—"}{" "}
                          <span className="text-xs text-text-secondary">
                            ({t(`plugins.process_plugin_states.${plugin.state}`, { defaultValue: plugin.state })})
                          </span>
                        </li>
                      ))}
                    </ul>
                  </DataTable.Cell>
                </DataTable.Row>
              ))}
            </DataTable.Body>
          </DataTable.Root>
        </div>
      ) : null}
    </Surface>
  )
}

export function AdminPluginDetail() {
  const { t } = useT("admin")
  const location = useLocation()
  const { name = "" } = useParams()
  const prefix = routePrefix(location.pathname)
  usePageTitle(t("page_title_plugin_detail"))

  const plugin = useQuery({
    queryKey: ["admin", "plugins", name],
    queryFn: () => fetchAdminPlugin(name),
    enabled: name.length > 0
  })

  return (
    <Page.Root aria-label={t("plugins.detail_aria")} gutter="responsive">
      <Page.Header>
        <Link className="text-sm font-medium text-brand hover:underline" to={withRoutePrefix("/admin/plugins", prefix)}>
          {t("plugins.back_to_plugins")}
        </Link>
      </Page.Header>
      {plugin.isPending ? <PanelMessage>{t("plugins.detail_loading")}</PanelMessage> : null}
      {plugin.isError ? <PanelMessage tone="error">{errorMessage(plugin.error, t("plugins.detail_error_load"))}</PanelMessage> : null}
      {plugin.isSuccess ? <PluginDetailView betaModeEnabled={plugin.data.beta_mode_enabled === true} plugin={plugin.data.plugin} /> : null}
    </Page.Root>
  )
}

function PluginsView({ plugins, betaModeEnabled, isFiltered }: { plugins: AdminPlugin[]; betaModeEnabled: boolean; isFiltered: boolean }) {
  const { t } = useT("admin")
  if (plugins.length === 0) {
    return (
      <section className="rounded border border-dashed border-gray-300 bg-white p-8 text-center dark:border-gray-700 dark:bg-gray-900">
        <SectionHeading>{isFiltered ? t("plugins.no_results_heading") : t("plugins.no_plugins_heading")}</SectionHeading>
        <p className="mt-2 text-sm text-gray-600 dark:text-gray-300">{isFiltered ? t("plugins.no_results_body") : t("plugins.no_plugins_body")}</p>
      </section>
    )
  }

  return (
    <section aria-label={t("plugins.list_aria")} className="space-y-4">
      {plugins.map((plugin) => (
        <PluginCard betaModeEnabled={betaModeEnabled} key={plugin.name} plugin={plugin} />
      ))}
    </section>
  )
}

function PluginCard({ plugin, betaModeEnabled }: { plugin: AdminPlugin; betaModeEnabled: boolean }) {
  const { t, i18n } = useT("admin")
  const displayName = localizedPluginMetadata(t, i18n, plugin.display_name_i18n_key, plugin.display_name || plugin.name)
  const description = localizedPluginMetadata(t, i18n, plugin.description_i18n_key, plugin.description)
  const longDescription = localizedPluginMetadata(t, i18n, plugin.long_description_i18n_key, plugin.long_description)
  const navigate = useNavigate()
  const dependsOn = plugin.depends_on || []
  const dependents = plugin.dependents || []
  const toggleState = usePluginToggle(plugin, betaModeEnabled, (nowEnabled) => {
    if (nowEnabled) {
      navigate(`/admin/plugins/${encodeURIComponent(plugin.name)}`)
    } else {
      pageReload.reloadPage()
    }
  })
  const { disableBlocked, disableBlockers } = toggleState
  const queryClient = useQueryClient()
  const clearQuarantine = useMutation({
    mutationFn: () => clearAdminPluginQuarantine(plugin.name),
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ["admin", "plugins"] })
  })
  const quarantineClearable = plugin.quarantine_clearable === true

  return (
    <article className="rounded border border-gray-200 bg-white p-4 shadow-sm dark:border-gray-700 dark:bg-gray-900">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <div className="flex flex-wrap items-center gap-2">
            {plugin.icon_url ? <img alt="" aria-hidden="true" className="h-5 w-5 shrink-0" src={plugin.icon_url} /> : null}
            <SectionHeading className="break-words">
              <Link className="hover:underline" to={`/admin/plugins/${encodeURIComponent(plugin.name)}`}>
                {displayName}
              </Link>
            </SectionHeading>
            {plugin.display_name && plugin.display_name !== plugin.name ? (
              <span className="font-mono text-xs text-gray-500 dark:text-gray-400">{plugin.name}</span>
            ) : null}
            <span className="rounded bg-gray-100 px-2 py-0.5 font-mono text-xs text-gray-600 dark:bg-gray-800 dark:text-gray-300">{plugin.version}</span>
            <StatusBadge status="required" label={t(`plugins.trust_labels.${plugin.trust_label}`)} />
            <StatusBadge status={plugin.enabled ? "enabled" : "disabled"} label={plugin.enabled ? t("plugins.enabled") : t("plugins.disabled")} />
            {!plugin.disableable ? <StatusBadge status="required" label={t("plugins.required")} /> : null}
            {plugin.experimental ? <StatusBadge status="experimental" label={t("plugins.experimental")} /> : null}
            {plugin.health && plugin.health.state !== "ok" ? (
              <StatusBadge status={plugin.health.state} label={t(`plugins.health_states.${plugin.health.state}`, { defaultValue: plugin.health.state })} />
            ) : null}
          </div>
          {plugin.health && plugin.health.reasons.length > 0 && plugin.health.state !== "ok" ? (
            <ul className="mt-2 list-disc space-y-1 pl-5 text-sm text-amber-700 dark:text-amber-300">
              {plugin.health.reasons.map((reason) => (
                <li key={reason}>{reason}</li>
              ))}
            </ul>
          ) : null}
          <RuntimeCircuits plugin={plugin} />
          <RuntimeFailures plugin={plugin} />
          <PluginJobHealth plugin={plugin} />
          {description ? <p className="mt-2 text-sm leading-6 text-gray-600 dark:text-gray-300">{description}</p> : null}
          {longDescription ? <p className="mt-2 whitespace-pre-line text-sm leading-6 text-gray-600 dark:text-gray-300">{longDescription}</p> : null}
          <div className="mt-3 flex flex-wrap items-center gap-2 text-xs text-gray-500 dark:text-gray-400">
            {plugin.category ? (
              <span>
                {t("plugins.category")}: <span className="font-mono">{plugin.category_label || plugin.category}</span>
              </span>
            ) : null}
            <span>
              {t("plugins.default_state")}: {plugin.default_enabled ? t("plugins.enabled") : t("plugins.disabled")}
            </span>
            {dependsOn.length > 0 ? (
              <span>
                {t("plugins.depends_on")}: <span className="font-mono">{dependsOn.join(", ")}</span>
              </span>
            ) : null}
            {dependents.length > 0 ? (
              <span>
                {t("plugins.required_by")}: <span className="font-mono">{dependents.join(", ")}</span>
              </span>
            ) : null}
          </div>
          {plugin.recommendation ? (
            <p className="mt-3 rounded border border-info/25 bg-info/10 px-3 py-2 text-sm leading-6 text-info">
              <span className="font-medium">{t("plugins.suggested")}</span> {plugin.recommendation.reason}{" "}
              <span className="font-mono text-xs">({plugin.recommendation.evidence})</span>
            </p>
          ) : null}
        </div>
        <div className="flex shrink-0 flex-col items-start gap-3 sm:items-end">
          <PluginToggleButton plugin={plugin} state={toggleState} />
          {quarantineClearable ? (
            <Button disabled={clearQuarantine.isPending} onClick={() => clearQuarantine.mutate()} type="button" variant="secondary">
              {clearQuarantine.isPending ? t("plugins.clearing_quarantine") : t("plugins.clear_quarantine")}
            </Button>
          ) : null}
        </div>
      </div>

      <PluginCascadeConfirmation state={toggleState} />

      {disableBlocked ? (
        <details className="mt-4">
          <summary className="cursor-pointer select-none text-xs font-medium uppercase text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200">
            {t("plugins.usage_heading")}
          </summary>
          <ul className="mt-2 list-disc space-y-1 pl-5 text-sm text-amber-700 dark:text-amber-300">
            {disableBlockers.map((blocker) => (
              <li key={`${blocker.kind}-${blocker.label}`}>
                {blocker.label}: {blocker.count}
              </li>
            ))}
          </ul>
        </details>
      ) : null}
    </article>
  )
}

function usePluginToggle(plugin: AdminPlugin, betaModeEnabled: boolean, onToggled: (nowEnabled: boolean) => void) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const [pendingCascade, setPendingCascade] = useState<AdminPluginDisableConfirmation | null>(null)
  const [experimentalBlock, setExperimentalBlock] = useState<AdminPluginExperimentalBlock | null>(null)
  const optIn = useMutation({
    mutationFn: enableBetaModeForInstance,
    onSuccess: () => pageReload.reloadPage()
  })
  const toggle = useMutation<AdminPluginTogglePayload | AdminPluginDisableConfirmation | AdminPluginExperimentalBlock, unknown, boolean | undefined>({
    mutationFn: (confirmCascade) => (plugin.enabled ? disableAdminPlugin(plugin.name, confirmCascade) : enableAdminPlugin(plugin.name)),
    onSuccess: (data) => {
      if ("requires_confirmation" in data && data.requires_confirmation) {
        setPendingCascade(data)
        return
      }
      if ("blocked_experimental_plugins" in data) {
        setExperimentalBlock(data)
        return
      }
      void queryClient.invalidateQueries({ queryKey: ["sidebar", "plugin_pages"] })
      onToggled(!plugin.enabled)
    }
  })
  const disableBlockers = plugin.disable_blockers || []
  const disableBlocked = plugin.enabled && disableBlockers.length > 0
  const experimentalEnableBlocked = plugin.experimental && !plugin.enabled && !betaModeEnabled

  let disableTooltip: string | undefined
  if (plugin.enabled && !plugin.disableable) {
    disableTooltip = t("plugins.required")
  } else if (disableBlocked) {
    disableTooltip = disableBlockers.length === 1 ? `${disableBlockers[0].label}: ${disableBlockers[0].count}` : t("plugins.disable_blocked_tooltip_many")
  }

  return { toggle, optIn, pendingCascade, setPendingCascade, experimentalBlock, disableTooltip, disableBlocked, disableBlockers, experimentalEnableBlocked }
}

type PluginToggleState = ReturnType<typeof usePluginToggle>

function PluginToggleButton({ plugin, state }: { plugin: AdminPlugin; state: PluginToggleState }) {
  const { t } = useT("admin")
  const { toggle, optIn, disableTooltip, disableBlocked, experimentalBlock, experimentalEnableBlocked } = state

  if (experimentalEnableBlocked) {
    return (
      <div className="max-w-xs text-sm">
        <p className="mb-2 text-gray-600 dark:text-gray-300">{t("plugins.experimental_opt_in_body")}</p>
        <Button disabled={optIn.isPending} onClick={() => optIn.mutate()} variant="secondary">
          {optIn.isPending ? t("plugins.saving") : t("plugins.enable_beta_mode")}
        </Button>
        {optIn.isError ? <p className="mt-2 text-sm text-red-700 dark:text-red-300">{errorMessage(optIn.error, t("plugins.error_toggle"))}</p> : null}
      </div>
    )
  }

  return (
    <div>
      <span title={disableTooltip}>
        <Button
          disabled={toggle.isPending || (plugin.enabled && (!plugin.disableable || disableBlocked))}
          onClick={() => toggle.mutate(undefined)}
          variant="secondary"
        >
          {toggle.isPending ? t("plugins.saving") : plugin.enabled ? t("plugins.disable") : t("plugins.enable")}
        </Button>
      </span>
      {toggle.isError ? <p className="mt-2 text-sm text-red-700 dark:text-red-300">{errorMessage(toggle.error, t("plugins.error_toggle"))}</p> : null}
      {experimentalBlock ? <p className="mt-2 max-w-xs text-sm text-amber-700 dark:text-amber-300">{experimentalBlock.message}</p> : null}
    </div>
  )
}

function PluginCascadeConfirmation({ state }: { state: PluginToggleState }) {
  const { t } = useT("admin")
  const { pendingCascade, setPendingCascade, toggle } = state
  if (!pendingCascade) return null

  return (
    <div className="mt-4 rounded border border-amber-300 bg-amber-50 p-3 text-sm dark:border-amber-700 dark:bg-amber-950">
      <p className="font-medium text-amber-900 dark:text-amber-200">{t("plugins.cascade_confirm_heading")}</p>
      <p className="mt-1 text-amber-800 dark:text-amber-300">{t("plugins.cascade_confirm_body")}</p>
      <ul className="mt-2 list-disc space-y-1 pl-5 text-amber-800 dark:text-amber-300">
        {pendingCascade.dependents.map((name) => (
          <li key={name}>{name}</li>
        ))}
      </ul>
      <div className="mt-3 flex gap-2">
        <Button disabled={toggle.isPending} onClick={() => toggle.mutate(true)} variant="danger">
          {toggle.isPending ? t("plugins.saving") : t("plugins.cascade_confirm_cta")}
        </Button>
        <Button disabled={toggle.isPending} onClick={() => setPendingCascade(null)} variant="secondary">
          {t("plugins.cascade_cancel")}
        </Button>
      </div>
    </div>
  )
}

function PluginMetadata({ plugin }: { plugin: AdminPlugin }) {
  const { t } = useT("admin")
  const rows: [string, ReactNode][] = []
  if (plugin.author) rows.push([t("plugins.author"), plugin.author])
  if (plugin.homepage) rows.push([t("plugins.homepage"), <HomepageLink homepage={plugin.homepage} key="homepage" />])

  if (rows.length === 0) return null

  return (
    <dl className="grid shrink-0 gap-1 text-xs sm:max-w-sm">
      {rows.map(([label, value]) => (
        <div className="grid gap-0.5" key={label}>
          <dt className="font-medium uppercase text-gray-500 dark:text-gray-400">{label}</dt>
          <dd className="break-all text-gray-700 dark:text-gray-200">{value}</dd>
        </div>
      ))}
    </dl>
  )
}

function HomepageLink({ homepage }: { homepage: string }) {
  return (
    <a className="text-info underline hover:no-underline" href={homepage} rel="noreferrer" target="_blank">
      {homepage}
    </a>
  )
}

function PluginDetailView({ plugin, betaModeEnabled }: { plugin: AdminPlugin; betaModeEnabled: boolean }) {
  const actionFocus = usePluginActionFocus()
  const navigate = useNavigate()
  useActionPublisher({ current: plugin.action_target ?? undefined })
  const params = new URLSearchParams(useLocation().search)
  const configTarget =
    params.get("releaseAction") === "configure" ? { type: "plugin", id: params.get("id") ?? "", revision: params.get("revision") ?? "" } : undefined
  const { t, i18n } = useT("admin")
  const displayName = localizedPluginMetadata(t, i18n, plugin.display_name_i18n_key, plugin.display_name || plugin.name)
  const description = localizedPluginMetadata(t, i18n, plugin.description_i18n_key, plugin.description)
  const longDescription = localizedPluginMetadata(t, i18n, plugin.long_description_i18n_key, plugin.long_description)
  const visibleLinks = (plugin.links || []).filter((link) => plugin.enabled || link.enabled_only === false)
  const disableBlockers = plugin.disable_blockers || []
  const disableBlocked = plugin.enabled && disableBlockers.length > 0
  const toggleState = usePluginToggle(plugin, betaModeEnabled, () => pageReload.reloadPage())
  const hostSurface = plugin.health?.host_surface
  const hostSurfaceFindings = hostSurface ? [...hostSurface.public, ...hostSurface.unlisted, ...hostSurface.dynamic] : []
  const showHostSurfaceDetails = plugin.health?.state !== "ok" && hostSurfaceFindings.length > 0

  return (
    <>
      <Page.Header className="block border-b border-gray-200 pb-5 dark:border-gray-700">
        <div className="flex flex-col gap-4 md:flex-row md:items-start md:justify-between">
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-3">
              {plugin.icon_url ? <img alt="" aria-hidden="true" className="h-9 w-9 shrink-0" src={plugin.icon_url} /> : null}
              <Page.Title className="break-words">{displayName}</Page.Title>
              <span className="font-mono text-sm text-gray-500 dark:text-gray-400">{plugin.name}</span>
              <StatusBadge status={plugin.enabled ? "enabled" : "disabled"} label={plugin.enabled ? t("plugins.enabled") : t("plugins.disabled")} />
              {plugin.experimental ? <StatusBadge status="experimental" label={t("plugins.experimental")} /> : null}
              {plugin.health ? (
                <StatusBadge
                  status={plugin.health.state}
                  label={`${t("plugins.health")}: ${t(`plugins.health_states.${plugin.health.state}`, { defaultValue: plugin.health.state })}`}
                />
              ) : null}
            </div>
            {plugin.health && plugin.health.reasons.length > 0 ? (
              <ul className="mt-3 list-disc space-y-1 pl-5 text-sm text-amber-700 dark:text-amber-300">
                {plugin.health.reasons.map((reason) => (
                  <li key={reason}>{reason}</li>
                ))}
              </ul>
            ) : null}
            <RuntimeCircuits plugin={plugin} />
            <RuntimeFailures plugin={plugin} />
            <PluginJobHealth plugin={plugin} />
            {showHostSurfaceDetails && hostSurface ? (
              <div className="mt-3 max-w-3xl rounded border border-amber-300 p-3 text-sm dark:border-amber-700">
                <div className="font-medium">{t("plugins.host_surface_details")}</div>
                {hostSurface.minimum_syrus_version ? (
                  <div className="mt-1">
                    {t("plugins.host_surface_minimum")}: <span className="font-mono">{hostSurface.minimum_syrus_version}</span>
                  </div>
                ) : null}
                <ul className="mt-2 space-y-1 font-mono text-xs">
                  {hostSurfaceFindings.map((finding) => (
                    <li key={`${finding.path}:${finding.line}:${finding.constant}`}>
                      {finding.constant} ({finding.tier}) — {finding.path}:{finding.line}
                    </li>
                  ))}
                </ul>
              </div>
            ) : null}
            {description ? <p className="mt-3 max-w-3xl text-sm leading-6 text-gray-700 dark:text-gray-200">{description}</p> : null}
            {longDescription ? (
              <p className="mt-3 max-w-3xl whitespace-pre-line text-sm leading-6 text-gray-600 dark:text-gray-300">{longDescription}</p>
            ) : null}
            {plugin.recommendation ? (
              <p className="mt-3 max-w-3xl rounded border border-info/25 bg-info/10 px-3 py-2 text-sm leading-6 text-info">
                <span className="font-medium">{t("plugins.suggested")}</span> {plugin.recommendation.reason}{" "}
                <span className="font-mono text-xs">({plugin.recommendation.evidence})</span>
              </p>
            ) : null}
          </div>
          <div className="flex shrink-0 flex-col items-start gap-3 md:items-end">
            <PluginToggleButton plugin={plugin} state={toggleState} />
            <PluginMetadata plugin={plugin} />
          </div>
        </div>
        <PluginCascadeConfirmation state={toggleState} />
        {disableBlocked ? (
          <details className="mt-4">
            <summary className="cursor-pointer select-none text-xs font-medium uppercase text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200">
              {t("plugins.usage_heading")}
            </summary>
            <ul className="mt-2 list-disc space-y-1 pl-5 text-sm text-amber-700 dark:text-amber-300">
              {disableBlockers.map((blocker) => (
                <li key={`${blocker.kind}-${blocker.label}`}>
                  {blocker.label}: {blocker.count}
                </li>
              ))}
            </ul>
          </details>
        ) : null}
        {visibleLinks.length > 0 ? (
          <div className="mt-4 flex flex-wrap gap-2">
            {visibleLinks.map((link) => (
              <a className={buttonClasses("primary")} href={link.href} key={`${link.kind}-${link.href}`}>
                {link.label}
              </a>
            ))}
          </div>
        ) : null}
      </Page.Header>

      <div className="grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_18rem]">
        <div className="min-w-0 space-y-6">
          <DetailSection title={t("plugins.config_heading")}>
            <div tabIndex={-1} ref={actionFocus("configure", Number(plugin.action_target?.id))}>
              <PluginConfigSection
                plugin={plugin}
                actionTarget={configTarget}
                onSaved={configTarget ? () => navigate({ search: "" }, { replace: true }) : undefined}
              />
            </div>
          </DetailSection>

          {(plugin.config_schema || []).length > 0 ? (
            <DetailSection title={t("plugins.config_history_heading")}>
              <PluginConfigHistory history={plugin.config_history || []} />
            </DetailSection>
          ) : null}

          <DetailSection title={t("plugins.docs_heading")}>
            {(plugin.docs || []).length > 0 ? (
              <div className="space-y-4">
                {(plugin.docs || []).map((doc) => (
                  <article
                    className="min-w-0 overflow-hidden rounded border border-gray-200 p-4 dark:border-gray-800"
                    data-testid="plugin-doc-card"
                    key={doc.path}
                  >
                    <div className="mb-2 flex min-w-0 flex-wrap items-center justify-between gap-2">
                      <SectionHeading className="break-words">{doc.title}</SectionHeading>
                      <span className="max-w-full break-all font-mono text-xs text-gray-500 dark:text-gray-400">{doc.path}</span>
                    </div>
                    <Markdown className="plugin-docs-prose min-w-0 text-sm text-gray-700 dark:text-gray-200" text={doc.body} />
                  </article>
                ))}
              </div>
            ) : (
              <EmptyText>{t("plugins.no_docs")}</EmptyText>
            )}
          </DetailSection>

          {/* Metrics table left off the shared column-config primitive: this is one
              specific plugin's own static metric declarations (a small, fixed-shape
              technical registry), not a cross-plugin record list an operator would
              filter/reorder -- same reasoning as ExtensionPointsTable below. */}
          <DetailSection title={t("plugins.metrics_heading")}>
            {(plugin.metrics || []).length > 0 ? (
              <DataTable.Root>
                <DataTable.Header>
                  <DataTable.Row>
                    <DataTable.HeadCell>{t("plugins.col_metric")}</DataTable.HeadCell>
                    <DataTable.HeadCell>{t("plugins.col_type")}</DataTable.HeadCell>
                    <DataTable.HeadCell>{t("plugins.col_tags")}</DataTable.HeadCell>
                    <DataTable.HeadCell>{t("plugins.col_availability")}</DataTable.HeadCell>
                  </DataTable.Row>
                </DataTable.Header>
                <DataTable.Body>
                  {(plugin.metrics || []).map((metric) => (
                    <DataTable.Row key={metric.name}>
                      <DataTable.Cell>
                        <div className="font-mono text-xs text-gray-800 dark:text-gray-100">{metric.name}</div>
                        {metric.comment ? <div className="mt-1 text-xs text-gray-500 dark:text-gray-400">{metric.comment}</div> : null}
                      </DataTable.Cell>
                      <DataTable.Cell className="font-mono text-xs text-gray-700 dark:text-gray-200">{metric.type}</DataTable.Cell>
                      <DataTable.Cell className="font-mono text-xs text-gray-700 dark:text-gray-200">
                        {metric.tags.length > 0 ? metric.tags.join(", ") : "-"}
                      </DataTable.Cell>
                      <DataTable.Cell>
                        <StatusBadge
                          status={metric.available ? "available" : "disabled"}
                          label={metric.available ? t("plugins.metric_available") : t("plugins.metric_unavailable")}
                        />
                      </DataTable.Cell>
                    </DataTable.Row>
                  ))}
                </DataTable.Body>
              </DataTable.Root>
            ) : (
              <EmptyText>{t("plugins.no_metrics")}</EmptyText>
            )}
          </DetailSection>

          <DetailSection title={t("plugins.extension_points_heading")}>
            {plugin.extension_points.length > 0 ? (
              <ExtensionPointsTable extensions={plugin.extension_points} />
            ) : (
              <EmptyText>{t("plugins.no_extension_points")}</EmptyText>
            )}
          </DetailSection>

          <DetailSection title={t("plugins.capabilities_heading")}>
            {(plugin.capabilities || []).length > 0 ? (
              <CapabilitiesTable capabilities={plugin.capabilities || []} />
            ) : (
              <EmptyText>{t("plugins.no_capabilities")}</EmptyText>
            )}
          </DetailSection>

          <DetailSection title={t("plugins.routes_heading")}>
            {(plugin.routes || []).length > 0 ? (
              <div className="space-y-2">
                {(plugin.routes || []).map((route, index) => (
                  <KeyValueLine key={index} label={`${route["verb"] || ""} ${route["path"] || ""}`} value={String(route["controller"] || "")} />
                ))}
              </div>
            ) : (
              <EmptyText>{t("plugins.no_routes")}</EmptyText>
            )}
          </DetailSection>
        </div>

        <aside className="space-y-4">
          <DetailSection title={t("plugins.metadata_heading")}>
            <div className="space-y-2">
              <KeyValueLine label={t("plugins.author")} value={plugin.author || "-"} />
              <KeyValueLine label={t("plugins.version")} value={plugin.version || "-"} />
              <KeyValueLine label={t("plugins.category")} value={plugin.category_label || plugin.category || "-"} />
              <KeyValueLine label={t("plugins.default_state")} value={plugin.default_enabled ? t("plugins.enabled") : t("plugins.disabled")} />
              <KeyValueLine label={t("plugins.disableable")} value={plugin.disableable ? t("plugins.yes") : t("plugins.no")} />
              <KeyValueLine label={t("plugins.homepage")} value={plugin.homepage ? <HomepageLink homepage={plugin.homepage} /> : "-"} />
              <KeyValueLine label={t("plugins.source")} value={plugin.source || "-"} />
              <KeyValueLine label={t("plugins.depends_on")} value={(plugin.depends_on || []).join(", ") || "-"} />
              <KeyValueLine label={t("plugins.optional_depends_on")} value={(plugin.optionally_depends_on || []).join(", ") || "-"} />
              <KeyValueLine label={t("plugins.required_by")} value={(plugin.dependents || []).join(", ") || "-"} />
              <KeyValueLine label={t("plugins.conflicts_with")} value={(plugin.conflicts_with || []).join(", ") || "-"} />
            </div>
          </DetailSection>
        </aside>
      </div>
    </>
  )
}

function RuntimeCircuits({ plugin }: { plugin: AdminPlugin }) {
  const { t, i18n } = useT("admin")
  return plugin.health?.circuits?.map((circuit) => (
    <p className="mt-2 text-sm text-amber-700 dark:text-amber-300" key={circuit.extension_point}>
      {t("plugins.circuit_open_detail", {
        extensionPoint: circuit.extension_point,
        count: circuit.failure_count,
        retryAt: new Date(circuit.retry_at).toLocaleString(i18n.language)
      })}
    </p>
  ))
}

function RuntimeFailures({ plugin }: { plugin: AdminPlugin }) {
  const { t, i18n } = useT("admin")
  return plugin.health?.failures?.map((failure) => (
    <p className="mt-2 text-sm text-amber-700 dark:text-amber-300" key={`${failure.extension_point}-${failure.operation}-${failure.exception_class}`}>
      {t("plugins.runtime_failure_detail", {
        extensionPoint: failure.extension_point,
        operation: failure.operation,
        exceptionClass: failure.exception_class,
        message: failure.message,
        count: failure.count,
        lastAt: new Date(failure.last_at).toLocaleString(i18n.language)
      })}
    </p>
  ))
}

function PluginJobHealth({ plugin }: { plugin: AdminPlugin }) {
  const { t } = useT("admin")
  const jobs = plugin.health?.jobs
  if (!jobs) return null

  return (
    <p className="mt-2 text-sm text-text-secondary">
      {t("plugins.job_health", { queue: jobs.queue, depth: jobs.depth, failed: jobs.failed_count, discarded: jobs.discarded_count })}
    </p>
  )
}

function DetailSection({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="min-w-0 space-y-3">
      <SectionHeading>{title}</SectionHeading>
      {children}
    </section>
  )
}

function EmptyText({ children }: { children: ReactNode }) {
  return <p className="text-sm text-gray-500 dark:text-gray-400">{children}</p>
}

function KeyValueLine({ label, value }: { label: string; value: ReactNode }) {
  return (
    <dl className="grid gap-1 text-sm">
      <dt className="font-medium text-gray-500 dark:text-gray-400">{label}</dt>
      <dd className="break-words text-gray-800 dark:text-gray-100">{value}</dd>
    </dl>
  )
}

// Left off the shared column-config primitive: this is one plugin's own
// static extension-point registrations (extension point + implementing
// class + availability) -- a small, fixed-shape technical registry, not a
// record list with optional application columns to declutter.
function ExtensionPointsTable({ extensions }: { extensions: AdminPluginExtensionPoint[] }) {
  const { t } = useT("admin")
  return (
    <DataTable.Root>
      <DataTable.Header>
        <DataTable.Row>
          <DataTable.HeadCell>{t("plugins.col_extension_point")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("plugins.col_class")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("plugins.col_availability")}</DataTable.HeadCell>
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
        {extensions.map((extension) => (
          <ExtensionPointRow extension={extension} key={`${extension.extension_point}-${extension.class_name}`} />
        ))}
      </DataTable.Body>
    </DataTable.Root>
  )
}

function CapabilitiesTable({ capabilities }: { capabilities: AdminPluginCapability[] }) {
  const { t } = useT("admin")
  const declarations = Array.from(
    capabilities
      .reduce((groups, capability) => {
        const key = `${capability.family}\0${capability.provider}`
        groups.set(key, [...(groups.get(key) || []), capability])
        return groups
      }, new Map<string, AdminPluginCapability[]>())
      .values()
  )
  return (
    <div className="space-y-3">
      {declarations.map((group) => (
        <p className="text-sm text-gray-700 dark:text-gray-200" key={`${group[0].family}-${group[0].provider}`}>
          {t("plugins.implements_summary", {
            provider: group[0].provider,
            family: group[0].family,
            capabilities: group.map((capability) => capability.capability).join(", ")
          })}
        </p>
      ))}
      <DataTable.Root>
        <DataTable.Header>
          <DataTable.Row>
            <DataTable.HeadCell>{t("plugins.col_family")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("plugins.col_capability")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("plugins.col_provider")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("plugins.col_key")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("plugins.col_tier")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("plugins.col_priority")}</DataTable.HeadCell>
          </DataTable.Row>
        </DataTable.Header>
        <DataTable.Body>
          {capabilities.map((capability) => (
            <DataTable.Row key={`${capability.family}-${capability.capability}-${capability.provider}`}>
              <DataTable.Cell className="font-mono text-xs">{capability.family}</DataTable.Cell>
              <DataTable.Cell className="font-mono text-xs">{capability.capability}</DataTable.Cell>
              <DataTable.Cell className="font-mono text-xs">{capability.provider}</DataTable.Cell>
              <DataTable.Cell className="font-mono text-xs">{capability.key || "-"}</DataTable.Cell>
              <DataTable.Cell>
                <StatusBadge status={capability.tier === "provisional" ? "experimental" : "registered"} label={capability.tier} />
              </DataTable.Cell>
              <DataTable.Cell className="font-mono text-xs">{capability.priority}</DataTable.Cell>
            </DataTable.Row>
          ))}
        </DataTable.Body>
      </DataTable.Root>
    </div>
  )
}

function ExtensionPointRow({ extension }: { extension: AdminPluginExtensionPoint }) {
  const { t } = useT("admin")
  const count = extension.availability.configured_count

  return (
    <DataTable.Row>
      <DataTable.Cell className="font-mono text-xs text-gray-700 dark:text-gray-200">{extensionPointLabel(extension.extension_point, t)}</DataTable.Cell>
      <DataTable.Cell className="font-mono text-xs text-gray-700 dark:text-gray-200">{extension.class_name}</DataTable.Cell>
      <DataTable.Cell>
        <div className="flex flex-wrap items-center gap-2">
          <StatusBadge label={extension.availability.label} status={extension.availability.status} />
          {typeof count === "number" ? <span className="text-xs text-gray-500 dark:text-gray-400">{t("plugins.configured_repos", { count })}</span> : null}
          {extension.availability.detail ? <span className="text-xs text-danger">{extension.availability.detail}</span> : null}
        </div>
      </DataTable.Cell>
    </DataTable.Row>
  )
}

function StatusBadge({ status, label }: { status: string; label: string }) {
  const tone = statusTone(status)
  return <span className={`rounded px-2 py-0.5 text-xs font-medium ${tone}`}>{label}</span>
}

function statusTone(status: string) {
  if (["available", "configured", "enabled", "registered"].includes(status)) return "bg-emerald-50 text-emerald-700 dark:bg-emerald-950 dark:text-emerald-300"
  if (status === "required") return "bg-info/10 text-info"
  if (status === "experimental") return "bg-amber-50 text-amber-700 dark:bg-amber-950 dark:text-amber-300"
  if (["disabled", "not_configured"].includes(status)) return "bg-gray-100 text-gray-600 dark:bg-gray-800 dark:text-gray-300"
  if (status === "error") return "bg-danger/10 text-danger"
  return "bg-amber-50 text-amber-700 dark:bg-amber-950 dark:text-amber-300"
}

function extensionPointLabel(point: string, t: (key: string, opts?: Record<string, unknown>) => string) {
  return t(`plugins.extension_points.${point}`, { defaultValue: point })
}

function localizedPluginMetadata(
  t: (key: string, opts?: Record<string, unknown>) => string,
  i18n: { language: string; getResource: (language: string, namespace: string, key: string) => unknown },
  key: string | null | undefined,
  fallback: string | null | undefined
) {
  if (!key) return fallback

  const namespaceSeparator = key.indexOf(":")
  if (namespaceSeparator < 1) return fallback

  const namespace = key.slice(0, namespaceSeparator)
  const resourceKey = key.slice(namespaceSeparator + 1)
  const activeLocaleValue = i18n.getResource(i18n.language, namespace, resourceKey)
  return typeof activeLocaleValue === "string" ? t(key, { lng: i18n.language, defaultValue: fallback || "" }) : fallback
}

function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" }) {
  return <div className={`p-4 text-sm ${tone === "error" ? "text-danger" : "text-text-secondary"}`}>{children}</div>
}
