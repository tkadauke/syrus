import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useRef, useState } from "react"
import { useActionPublisher } from "@app/pluginSdk"
import { useLocation, useNavigate } from "react-router-dom"
import { Button, Checkbox, CodeSurface, DataTable, Notice, Page, PageHeading, Pill, Section, SectionHeading, Select, Text, Toolbar } from "@app/components/ui"
import { AdminEventFilterBar, AdminEventLogTable, type AdminEventFilterField, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import type { SemanticTone } from "@app/components/ui"
import { useConfirm } from "@app/hooks/useConfirm"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useT } from "@app/hooks/useT"
import { buildFlatFilterLink } from "@app/lib/flatFilterLink"
import {
  deletePluginServiceVolume,
  fetchPluginServiceDetails,
  fetchPluginServiceLogs,
  fetchPluginServiceVolumes,
  fetchPluginServices,
  runPluginServiceAction,
  type DetailFormat,
  type PluginService,
  type PluginServiceVolume
} from "../api/pluginServices"

const QUERY_KEY = ["admin", "plugin_services"]
const LOG_TAILS = [100, 200, 500, 1000, 2000]
const FILTER_FIELDS = ["service", "plugin", "state", "image", "endpoint", "volume", "volume_plugin", "volume_state", "min_size"] as const

const STATE_TONES: Record<string, SemanticTone> = {
  running: "success",
  starting: "info",
  pulling: "info",
  pending: "info",
  stopped: "warning",
  unhealthy: "warning",
  absent: "neutral",
  error: "danger",
  unavailable: "danger",
  unconfigured: "danger"
}

export function AdminPluginServices() {
  const { t } = useT("plugin_runtime")
  const location = useLocation()
  usePageTitle(t("heading"))
  const [logsFor, setLogsFor] = useState<string | null>(null)
  const [detailsFor, setDetailsFor] = useState<string | null>(null)
  const services = useQuery({
    queryKey: QUERY_KEY,
    queryFn: fetchPluginServices,
    staleTime: 0,
    refetchInterval: 10_000
  })
  const volumes = useQuery({
    queryKey: [...QUERY_KEY, "volumes"],
    queryFn: fetchPluginServiceVolumes,
    staleTime: 60_000,
    refetchInterval: 60_000
  })
  const payload = services.data
  const navigate = useNavigate()
  const target = new URLSearchParams(location.hash.slice(1))
  const volumeName = target.get("remove")
  const logs = target.get("logs")
  const revision = target.get("revision")
  const selectedVolume = volumes.data?.volumes.find((row) => row.name === volumeName && !row.in_use && row.action_revision === revision)
  const selectedService = payload?.services.find((row) => row.service === logs && row.actions.includes("logs") && row.action_revision === revision)
  const panels = new Set([selectedService?.service, logsFor, detailsFor].filter(Boolean))
  const current = panels.size === 1 ? payload?.services.find((row) => panels.has(row.service)) : undefined
  useActionPublisher({ current: current?.action_revision ? { type: "service", id: current.service, revision: current.action_revision } : undefined })
  const closeReview = () => navigate(location.pathname, { replace: true })

  return (
    <Page.Root aria-label={t("heading")} gutter="responsive" size="wide">
      <Page.Header className="border-b border-border pb-4">
        <Page.HeadingGroup>
          <Text className="font-medium uppercase" variant="caption" tone="muted">
            {t("admin:section_label")}
          </Text>
          <PageHeading>{t("heading")}</PageHeading>
          <Page.Description className="max-w-3xl">{t("description")}</Page.Description>
        </Page.HeadingGroup>
        <Button disabled={services.isFetching} onClick={() => void services.refetch()} size="sm" variant="secondary">
          {t("refresh")}
        </Button>
      </Page.Header>

      {services.isPending ? <Text tone="muted">{t("loading")}</Text> : null}
      {services.isError ? <Notice tone="danger">{t("load_error")}</Notice> : null}

      {payload ? (
        <>
          {!payload.manageable ? <Notice tone="info">{t("external_notice")}</Notice> : null}
          {payload.manager_error ? <Notice tone="warning">{t("manager_unreachable", { error: payload.manager_error })}</Notice> : null}

          {logs &&
            (selectedService ? <LogsPanel name={selectedService.service} onClose={closeReview} /> : <Notice tone="warning">{t("actions.stale")}</Notice>)}
          {volumes.data?.manager_error && !payload.manager_error ? (
            <Notice tone="warning">{t("manager_unreachable", { error: volumes.data.manager_error })}</Notice>
          ) : null}
          {volumeName && !volumes.isPending && (
            <Toolbar>
              {volumes.data?.manager_error ? null : selectedVolume ? (
                <>
                  <Text>{selectedVolume.name}</Text>
                  <DeleteVolumeButton volume={selectedVolume} account={target.get("account")} />
                </>
              ) : (
                <Notice tone="warning">{t("actions.stale")}</Notice>
              )}
              <Button variant="secondary" onClick={closeReview}>
                {t("common:cancel")}
              </Button>
            </Toolbar>
          )}
          <AdminEventFilterBar
            buildLink={buildFlatFilterLink(FILTER_FIELDS)}
            clearLabel={t("clear_filters")}
            fields={pluginServiceFilterFields(t)}
            search={location.search}
            searchLabel={t("search")}
          />

          {filterServices(payload.services, location.search).length === 0 ? (
            <Text tone="muted">{t("empty")}</Text>
          ) : (
            <ServicesTable
              services={filterServices(payload.services, location.search)}
              onShowLogs={setLogsFor}
              logsFor={logsFor}
              onShowDetails={setDetailsFor}
              detailsFor={detailsFor}
            />
          )}

          {detailsFor ? <DetailsPanel key={detailsFor} name={detailsFor} onClose={() => setDetailsFor(null)} /> : null}
          {logsFor ? <LogsPanel name={logsFor} onClose={() => setLogsFor(null)} /> : null}

          {filterVolumes(volumes.data?.volumes ?? [], location.search).length > 0 ? (
            <VolumesSection volumes={filterVolumes(volumes.data?.volumes ?? [], location.search)} />
          ) : null}
        </>
      ) : null}
    </Page.Root>
  )
}

function pluginServiceFilterFields(t: (key: string) => string): AdminEventFilterField[] {
  return [
    { name: "service", label: t("filter_service") },
    { name: "plugin", label: t("filter_plugin") },
    { name: "state", label: t("filter_state") },
    { name: "image", label: t("filter_image") },
    { name: "endpoint", label: t("filter_endpoint") },
    { name: "volume", label: t("filter_volume") },
    { name: "volume_plugin", label: t("filter_volume_plugin") },
    {
      name: "volume_state",
      label: t("filter_volume_state"),
      options: [
        { label: t("volume_in_use"), value: "in_use" },
        { label: t("volume_unused"), value: "unused" }
      ]
    },
    { name: "min_size", label: t("filter_min_size"), inputMode: "numeric" }
  ]
}

function includesText(value: string | null | undefined, query: string | null) {
  return !query || (value ?? "").toLowerCase().includes(query.toLowerCase())
}

function filterServices(services: PluginService[], search: string) {
  const params = new URLSearchParams(search)
  return services.filter(
    (service) =>
      includesText(service.service, params.get("service")) &&
      includesText(service.plugin, params.get("plugin")) &&
      includesText(service.state, params.get("state")) &&
      includesText(service.image, params.get("image")) &&
      includesText(service.endpoint, params.get("endpoint"))
  )
}

function filterVolumes(volumes: PluginServiceVolume[], search: string) {
  const params = new URLSearchParams(search)
  const minSize = Number(params.get("min_size") || "")
  return volumes.filter(
    (volume) =>
      includesText(volume.name, params.get("volume")) &&
      includesText(volume.plugin, params.get("volume_plugin")) &&
      (!params.get("volume_state") || (params.get("volume_state") === "in_use" ? volume.in_use : !volume.in_use)) &&
      (!Number.isFinite(minSize) || minSize <= 0 || (volume.size_bytes ?? 0) >= minSize)
  )
}

type PanelProps = {
  onShowLogs: (name: string) => void
  logsFor: string | null
  onShowDetails: (name: string) => void
  detailsFor: string | null
}

function ServicesTable({ services, ...panels }: { services: PluginService[] } & PanelProps) {
  const { t } = useT("plugin_runtime")
  const columns: Array<AdminEventLogTableColumn<PluginService>> = [
    {
      key: "service",
      header: t("col_service"),
      required: true,
      sort: "service",
      sortValue: (service) => service.service,
      className: "font-mono text-xs",
      render: (service) => service.service
    },
    { key: "plugin", header: t("col_plugin"), sort: "plugin", sortValue: (service) => service.plugin || "", render: (service) => service.plugin ?? "-" },
    {
      key: "state",
      header: t("col_state"),
      sort: "state",
      sortValue: (service) => service.state,
      render: (service) => (
        <>
          <div className="flex flex-wrap items-center gap-1.5">
            <Pill tone={STATE_TONES[service.state] ?? "neutral"}>{t(`state.${service.state}`, { defaultValue: service.state })}</Pill>
            {service.privileged ? <Pill tone="danger">{t("privileged")}</Pill> : null}
            {service.held ? <Pill tone="warning">{t("held")}</Pill> : null}
            {!service.desired ? <Pill tone="neutral">{t("orphaned")}</Pill> : null}
          </div>
          {service.error ? (
            <Text className="mt-1 break-words" variant="caption" tone="danger">
              {service.error}
            </Text>
          ) : null}
        </>
      )
    },
    {
      key: "image",
      header: t("col_image"),
      sort: "image",
      sortValue: (service) => service.image || "",
      className: "break-all font-mono text-xs",
      render: (service) => service.image ?? "-"
    },
    {
      key: "endpoint",
      header: t("col_endpoint"),
      sort: "endpoint",
      sortValue: (service) => service.endpoint || "",
      className: "font-mono text-xs",
      render: (service) => service.endpoint ?? "-"
    },
    {
      key: "actions",
      header: t("col_actions"),
      pin: "end",
      align: "right",
      required: true,
      render: (service) => <ServiceActions service={service} {...panels} />
    }
  ]

  return (
    <AdminEventLogTable
      columns={columns}
      defaultSort={{ column: "service", direction: "asc" }}
      getRowKey={(service) => service.service}
      localSort
      panel={{ summary: t("heading"), meta: `${services.length} services` }}
      rows={services}
      storageKey="syrus.admin.plugin_services.services.columns"
    />
  )
}

function ServiceActions({ service, onShowLogs, logsFor, onShowDetails, detailsFor }: { service: PluginService } & PanelProps) {
  const { t } = useT("plugin_runtime")
  const queryClient = useQueryClient()
  const { confirm, dialog } = useConfirm()
  const action = useMutation({
    mutationFn: (name: "stop" | "start" | "restart") => runPluginServiceAction(service.service, name),
    onSettled: () => {
      void queryClient.invalidateQueries({ queryKey: QUERY_KEY })
      void queryClient.invalidateQueries({ queryKey: ["admin", "plugin_services_logs", service.service] })
    }
  })

  async function run(name: "stop" | "start" | "restart") {
    if (name !== "start") {
      const confirmed = await confirm({
        message: t(name === "stop" ? "confirm_stop" : "confirm_restart", { service: service.service, plugin: service.plugin ?? "" }),
        destructive: name === "stop"
      })
      if (!confirmed) return
    }
    action.mutate(name)
  }

  return (
    <div className="flex flex-col items-end gap-1">
      {dialog}
      <Toolbar className="justify-end">
        {service.actions.includes("start") ? (
          <Button disabled={action.isPending} onClick={() => void run("start")} size="sm" variant="primary">
            {t("start")}
          </Button>
        ) : null}
        {service.actions.includes("restart") ? (
          <Button disabled={action.isPending} onClick={() => void run("restart")} size="sm" variant="secondary">
            {t("restart")}
          </Button>
        ) : null}
        {service.actions.includes("stop") ? (
          <Button disabled={action.isPending} onClick={() => void run("stop")} size="sm" variant="danger">
            {t("stop")}
          </Button>
        ) : null}
        {service.actions.includes("details") ? (
          <Button aria-pressed={detailsFor === service.service} onClick={() => onShowDetails(service.service)} size="sm" variant="secondary">
            {t("details")}
          </Button>
        ) : null}
        {service.actions.includes("logs") ? (
          <Button aria-pressed={logsFor === service.service} onClick={() => onShowLogs(service.service)} size="sm" variant="secondary">
            {t("logs")}
          </Button>
        ) : null}
      </Toolbar>
      {action.isError ? (
        <Text variant="caption" tone="danger">
          {action.error instanceof Error ? action.error.message : t("action_failed")}
        </Text>
      ) : null}
    </div>
  )
}

function LogsPanel({ name, onClose }: { name: string; onClose: () => void }) {
  const { t } = useT("plugin_runtime")
  const [tail, setTail] = useState(200)
  const [follow, setFollow] = useState(false)
  const [output, setOutput] = useState("")
  const cursor = useRef<string | null>(null)
  const incrementalRequest = useRef(false)
  const logs = useQuery({
    queryKey: ["admin", "plugin_services_logs", name, tail],
    queryFn: () => {
      incrementalRequest.current = follow && cursor.current !== null
      return fetchPluginServiceLogs(name, tail, follow ? cursor.current : null)
    },
    staleTime: 0,
    refetchInterval: follow ? 3_000 : false
  })

  useEffect(() => {
    if (!logs.data) return
    setOutput((current) => (incrementalRequest.current ? current + logs.data.logs : logs.data.logs))
    cursor.current = logs.data.cursor
  }, [logs.data])

  useEffect(() => {
    cursor.current = null
    setOutput("")
  }, [name, tail])

  return (
    <Section.Root aria-label={t("logs_heading", { service: name })}>
      <div className="mb-3 flex flex-wrap items-center justify-between gap-3">
        <SectionHeading>{t("logs_heading", { service: name })}</SectionHeading>
        <Toolbar>
          <label className="text-sm text-text-primary" htmlFor="plugin-service-log-tail">
            {t("lines")}
          </label>
          <Select fullWidth={false} id="plugin-service-log-tail" onChange={(event) => setTail(Number(event.target.value))} value={tail}>
            {LOG_TAILS.map((value) => (
              <option key={value} value={value}>
                {value}
              </option>
            ))}
          </Select>
          <Checkbox checked={follow} label={t("follow")} onChange={(event) => setFollow(event.target.checked)} />
          <Button disabled={logs.isFetching} onClick={() => void logs.refetch()} size="sm" variant="secondary">
            {t("refresh")}
          </Button>
          <Button onClick={onClose} size="sm" variant="secondary">
            {t("close_logs")}
          </Button>
        </Toolbar>
      </div>
      {logs.isError ? <Notice tone="danger">{logs.error instanceof Error ? logs.error.message : t("logs_error")}</Notice> : null}
      <CodeSurface
        aria-label={t("logs_output", { service: name })}
        code={logs.isPending ? t("loading") : output || t("logs_empty")}
        copyLabel={t("copy_logs")}
        maxHeightClassName="max-h-[32rem]"
      />
    </Section.Root>
  )
}

function formatValue(value: string | number | null | undefined, format: DetailFormat) {
  if (value === null || value === undefined || value === "") return "-"
  if (format === "bytes" && typeof value === "number") return formatBytes(value)
  if (format === "number" && typeof value === "number") return value.toLocaleString()
  if (format === "time") return new Date(String(value)).toLocaleString()
  return String(value)
}

// What the service says about itself (PluginRuntime::Service
// service_details): a few headline numbers and, optionally, a table. Labels
// are i18n keys in the owning plugin's namespace.
function DetailsPanel({ name, onClose }: { name: string; onClose: () => void }) {
  const { t } = useT("plugin_runtime")
  const [page, setPage] = useState(1)
  const details = useQuery({
    queryKey: ["admin", "plugin_services_details", name, page],
    queryFn: () => fetchPluginServiceDetails(name, page),
    staleTime: 0,
    refetchInterval: 30_000
  })
  const data = details.data?.details

  useEffect(() => {
    if (data?.pagination && data.pagination.page !== page) setPage(data.pagination.page)
  }, [data?.pagination, page])

  return (
    <Section.Root aria-label={t("details_heading", { service: name })}>
      <div className="mb-3 flex flex-wrap items-center justify-between gap-3">
        <SectionHeading>{t("details_heading", { service: name })}</SectionHeading>
        <Toolbar>
          <Button disabled={details.isFetching} onClick={() => void details.refetch()} size="sm" variant="secondary">
            {t("refresh")}
          </Button>
          <Button onClick={onClose} size="sm" variant="secondary">
            {t("close_logs")}
          </Button>
        </Toolbar>
      </div>
      {details.isPending ? <Text tone="muted">{t("loading")}</Text> : null}
      {details.isError ? <Notice tone="danger">{details.error instanceof Error ? details.error.message : t("details_error")}</Notice> : null}
      {data ? (
        <div className="space-y-4">
          <dl className="grid grid-cols-2 gap-3 md:grid-cols-4">
            {data.summary.map((item) => (
              <div className="rounded border border-border bg-surface px-3 py-2" key={item.label_key}>
                <dt className="text-xs text-text-secondary">{t(item.label_key)}</dt>
                <dd className="mt-1 text-lg font-semibold text-text-primary">{formatValue(item.value, item.format)}</dd>
              </div>
            ))}
          </dl>
          {data.table && data.table.rows.length > 0 ? (
            <DataTable.Root>
              <DataTable.Header>
                <DataTable.Row>
                  {data.table.columns.map((column) => (
                    <DataTable.HeadCell key={column.key}>{t(column.label_key)}</DataTable.HeadCell>
                  ))}
                </DataTable.Row>
              </DataTable.Header>
              <DataTable.Body>
                {data.table.rows.map((row, index) => (
                  <DataTable.Row key={index}>
                    {data.table?.columns.map((column) => (
                      <DataTable.Cell className={column.format === "text" ? "break-words" : "whitespace-nowrap"} key={column.key}>
                        {formatValue(row[column.key], column.format)}
                      </DataTable.Cell>
                    ))}
                  </DataTable.Row>
                ))}
              </DataTable.Body>
            </DataTable.Root>
          ) : null}
          {data.pagination && data.pagination.total_pages > 1 ? (
            <div className="flex items-center justify-between text-sm text-text-secondary">
              <span>{`${(data.pagination.page - 1) * data.pagination.per_page + 1}–${Math.min(data.pagination.page * data.pagination.per_page, data.pagination.total)} of ${data.pagination.total}`}</span>
              <div className="flex gap-2">
                {page > 1 ? (
                  <Button onClick={() => setPage((current) => current - 1)} size="sm" variant="secondary">
                    {t("previous")}
                  </Button>
                ) : (
                  <span className="rounded border border-border px-3 py-1 text-text-muted opacity-60">{t("previous")}</span>
                )}
                {page < data.pagination.total_pages ? (
                  <Button onClick={() => setPage((current) => current + 1)} size="sm" variant="secondary">
                    {t("next")}
                  </Button>
                ) : (
                  <span className="rounded border border-border px-3 py-1 text-text-muted opacity-60">{t("next")}</span>
                )}
              </div>
            </div>
          ) : null}
        </div>
      ) : null}
    </Section.Root>
  )
}

function formatBytes(bytes: number) {
  const units = ["B", "KB", "MB", "GB", "TB"]
  let value = bytes
  let unit = 0
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024
    unit += 1
  }
  return `${value.toFixed(unit === 0 ? 0 : 1)} ${units[unit]}`
}

// Stored data: the volumes plugin services keep. One whose service has no
// container belongs to a disabled or removed plugin and can be deleted here.
function VolumesSection({ volumes }: { volumes: PluginServiceVolume[] }) {
  const { t } = useT("plugin_runtime")
  const columns: Array<AdminEventLogTableColumn<PluginServiceVolume>> = [
    {
      key: "name",
      header: t("col_volume"),
      required: true,
      sort: "name",
      sortValue: (volume) => volume.name,
      className: "font-mono text-xs",
      render: (volume) => volume.name
    },
    { key: "plugin", header: t("col_plugin"), sort: "plugin", sortValue: (volume) => volume.plugin || "", render: (volume) => volume.plugin ?? "-" },
    {
      key: "size",
      header: t("col_size"),
      sort: "size",
      sortValue: (volume) => volume.size_bytes ?? -1,
      render: (volume) => (typeof volume.size_bytes === "number" ? formatBytes(volume.size_bytes) : "-")
    },
    {
      key: "state",
      header: t("col_state"),
      sort: "state",
      sortValue: (volume) => (volume.in_use ? 1 : 0),
      render: (volume) => <Pill tone={volume.in_use ? "success" : "neutral"}>{volume.in_use ? t("volume_in_use") : t("volume_unused")}</Pill>
    },
    {
      key: "actions",
      header: t("col_actions"),
      pin: "end",
      align: "right",
      required: true,
      render: (volume) => (volume.in_use ? null : <DeleteVolumeButton volume={volume} />)
    }
  ]

  return (
    <Section.Root aria-label={t("volumes_heading")}>
      <SectionHeading>{t("volumes_heading")}</SectionHeading>
      <Text className="mb-3" tone="muted">
        {t("volumes_description")}
      </Text>
      <AdminEventLogTable
        columns={columns}
        defaultSort={{ column: "name", direction: "asc" }}
        getRowKey={(volume) => volume.name}
        localSort
        panel={{ summary: t("volumes_heading"), meta: `${volumes.length} volumes` }}
        rows={volumes}
        storageKey="syrus.admin.plugin_services.volumes.columns"
      />
    </Section.Root>
  )
}

function DeleteVolumeButton({ volume, account }: { volume: PluginServiceVolume; account?: string | null }) {
  const { t } = useT("plugin_runtime")
  const queryClient = useQueryClient()
  const { confirm, dialog } = useConfirm()
  const remove = useMutation({
    mutationFn: () => deletePluginServiceVolume(volume.name, account && volume.action_revision ? { account, revision: volume.action_revision } : undefined),
    onSettled: () => void queryClient.invalidateQueries({ queryKey: QUERY_KEY })
  })

  async function onDelete() {
    const confirmed = await confirm({ message: t("confirm_delete_volume", { volume: volume.name, plugin: volume.plugin ?? "" }), destructive: true })
    if (confirmed) remove.mutate()
  }

  return (
    <div className="flex flex-col items-end gap-1">
      {dialog}
      <Button disabled={remove.isPending} onClick={() => void onDelete()} size="sm" variant="danger">
        {t("delete_volume")}
      </Button>
      {remove.isError ? (
        <Text variant="caption" tone="danger">
          {remove.error instanceof Error ? remove.error.message : t("action_failed")}
        </Text>
      ) : null}
    </div>
  )
}

export default AdminPluginServices
