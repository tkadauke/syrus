import { ReleaseOperation } from "./ReleaseOperation"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Button } from "../components/Button"
import { PageHeading, SectionHeading } from "../components/Heading"
import { DataTable } from "../components/ui"
import { fetchRuntimeImageHealth, reconcileRuntimeImages, runtimeImageAuditExportPath, type HealthCheck } from "../api/runtimeImages"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"

const queryKey = ["admin", "runtime_images"] as const

export function RuntimeImageOperations() {
  const { t } = useT("admin")
  const client = useQueryClient()
  const query = useQuery({ queryKey, queryFn: fetchRuntimeImageHealth, refetchInterval: 30_000 })
  const reconcile = useMutation({ mutationFn: reconcileRuntimeImages, onSuccess: () => client.invalidateQueries({ queryKey }) })

  return (
    <main aria-label={t("aria_runtime_image_operations")} className="mx-auto max-w-7xl space-y-6 p-6">
      <header className="flex flex-wrap items-start justify-between gap-3 border-b border-border pb-4">
        <div>
          <PageHeading>{t("runtime_image_operations.heading")}</PageHeading>
          <p className="mt-1 text-sm text-text-secondary">{t("runtime_image_operations.description")}</p>
        </div>
        <div className="flex gap-2">
          <Button disabled={reconcile.isPending} onClick={() => reconcile.mutate()} variant="secondary">
            {t("runtime_image_operations.reconcile")}
          </Button>
          <a
            className="rounded border border-border px-3 py-2 text-sm font-medium text-text-primary hover:bg-surface-secondary"
            href={runtimeImageAuditExportPath}
          >
            {t("runtime_image_operations.export")}
          </a>
        </div>
      </header>
      <ReleaseOperation />
      {query.isPending ? <p>{t("runtime_image_operations.loading")}</p> : null}
      {query.isError ? (
        <p role="alert" className="text-danger">
          {errorMessage(query.error, t("runtime_image_operations.error"))}
        </p>
      ) : null}
      {reconcile.isError ? (
        <p role="alert" className="text-danger">
          {t("runtime_image_operations.reconcile_error")}
        </p>
      ) : null}
      {query.data ? <Operations data={query.data} /> : null}
    </main>
  )
}

function Operations({ data }: { data: Awaited<ReturnType<typeof fetchRuntimeImageHealth>> }) {
  const { t } = useT("admin")
  const totals = [
    ["queued", data.builds.requests.queued || 0],
    ["registry", data.pulls.registry_unavailable || 0],
    ["cache", data.cache.reduce((sum, row) => sum + row.bytes, 0)],
    ["incompatible", data.incompatible_environments.length],
    ["revoked", data.revocations.images],
    ["orphans", data.reconciliation.orphans],
    ["retained", data.retained.count],
    ["failed", data.reconciliation.failed]
  ] as const
  return (
    <>
      <section aria-label={t("runtime_image_operations.summary")} className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        {totals.map(([key, value]) => (
          <article className="rounded border border-border bg-surface p-4" key={key}>
            <p className="text-sm text-text-secondary">{t(`runtime_image_operations.cards.${key}`)}</p>
            <p className="mt-1 text-2xl font-semibold text-text-primary">{key === "cache" ? formatBytes(value) : value}</p>
          </article>
        ))}
      </section>
      <section>
        <SectionHeading>{t("runtime_image_operations.health")}</SectionHeading>
        <div className="mt-3 grid gap-3 md:grid-cols-2">
          {data.checks.map((check) => (
            <CheckCard check={check} key={check.name} />
          ))}
        </div>
      </section>
      <section className="grid gap-6 lg:grid-cols-2">
        <div>
          <SectionHeading>{t("runtime_image_operations.workers")}</SectionHeading>
          <DataTable.Root density="compact" wrapperClassName="mt-3">
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("runtime_image_operations.host")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("runtime_image_operations.entries")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("runtime_image_operations.bytes")}</DataTable.HeadCell>
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {data.cache.map((row) => (
                <DataTable.Row key={row.hostname}>
                  <DataTable.Cell>{row.hostname}</DataTable.Cell>
                  <DataTable.Cell>{row.entries}</DataTable.Cell>
                  <DataTable.Cell>{formatBytes(row.bytes)}</DataTable.Cell>
                </DataTable.Row>
              ))}
            </DataTable.Body>
          </DataTable.Root>
        </div>
        <div>
          <SectionHeading>{t("runtime_image_operations.audit")}</SectionHeading>
          <ol className="mt-3 space-y-2">
            {data.recent_audit.map((event) => (
              <li className="rounded border border-border bg-surface p-3 text-sm" key={event.id}>
                <span className="font-medium">{event.event_type}</span> · {event.outcome}
                <time className="block text-xs text-text-secondary" dateTime={event.occurred_at}>
                  {new Date(event.occurred_at).toLocaleString()}
                </time>
              </li>
            ))}
          </ol>
        </div>
      </section>
    </>
  )
}

function CheckCard({ check }: { check: HealthCheck }) {
  const tone = check.status === "fail" ? "border-danger bg-danger/5" : check.status === "warn" ? "border-warning bg-warning/5" : "border-border bg-surface"
  return (
    <article className={`rounded border p-4 ${tone}`}>
      <div className="flex items-center justify-between gap-2">
        <h3 className="font-medium text-text-primary">{check.name}</h3>
        <span className="rounded-full border border-current px-2 py-0.5 text-xs uppercase">{check.status}</span>
      </div>
      <p className="mt-1 text-sm text-text-secondary">{check.detail}</p>
    </article>
  )
}

function formatBytes(value: number) {
  return new Intl.NumberFormat(undefined, { style: "unit", unit: value >= 1_000_000_000 ? "gigabyte" : "megabyte", maximumFractionDigits: 1 }).format(
    value / (value >= 1_000_000_000 ? 1_000_000_000 : 1_000_000)
  )
}
