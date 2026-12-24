import { useEffect, useState } from "react"
import { useQuery } from "@tanstack/react-query"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { Select } from "@app/components/Select"
import { Notice } from "@app/components/ui"
import { TonePill } from "@app/components/StatusPill"
import { useT } from "@app/hooks/useT"
import { fetchMonitorDiff, fetchMonitorVersions, type DefinitionChange, type VersionEntry } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { formatValue } from "./format"

const APPROVAL_TONES = { not_required: "gray", pending: "amber", approved: "green", rejected: "red" } as const

export function VersionStatePills({ version }: { version: VersionEntry }) {
  const { t } = useT("monitors")
  return (
    <>
      {version.current ? <TonePill tone="blue">{t("version_current")}</TonePill> : null}
      {version.approval_state !== "not_required" ? (
        <TonePill tone={APPROVAL_TONES[version.approval_state] ?? "gray"}>{t(`approval_${version.approval_state}`)}</TonePill>
      ) : null}
    </>
  )
}

function ChangeValue({ label, value }: { label: string; value: unknown }) {
  if (value === null || value === undefined) return null
  return (
    <div>
      <div className="text-xs text-text-muted">{label}</div>
      <pre className="whitespace-pre-wrap break-words rounded bg-surface-subtle p-2 font-mono text-xs text-text-primary">{formatValue(value)}</pre>
    </div>
  )
}

function ChangeEntry({ change }: { change: DefinitionChange }) {
  const { t } = useT("monitors")
  const target = [change.section, change.step_id, change.assertion_id].filter(Boolean).join(" / ")

  return (
    <li
      className="space-y-2 rounded-[var(--radius-panel)] border border-border bg-surface px-3 py-2"
      data-change-kind={change.kind}
      data-loosening={change.loosening}
    >
      <div className="flex flex-wrap items-center gap-2 text-sm">
        <span className="font-medium text-text-primary">{t(`change_${change.kind}`, { defaultValue: change.kind })}</span>
        {target ? <span className="font-mono text-xs text-text-muted">{target}</span> : null}
        {change.loosening ? <TonePill tone="amber">{t("change_loosening")}</TonePill> : null}
      </div>
      <div className="grid gap-2 sm:grid-cols-2">
        <ChangeValue label={t("diff_before")} value={change.before} />
        <ChangeValue label={t("diff_after")} value={change.after} />
      </div>
    </li>
  )
}

// The structured diff between two versions: one entry per change, each saying
// what happened to which step or assertion and whether it loosens a check.
export function VersionDiff({ monitorId, from, to }: { monitorId: number; from: number; to: number }) {
  const { t } = useT("monitors")
  const query = useQuery({
    queryKey: [...MONITORS_QUERY_KEY, "diff", monitorId, from, to],
    queryFn: () => fetchMonitorDiff(monitorId, from, to),
    staleTime: 60_000
  })

  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("diff_error_loading")}</Notice>

  const { changes, loosening } = query.data
  return (
    <section aria-label={t("diff_aria", { from, to })} className="space-y-2">
      <div className="flex flex-wrap items-center gap-2 text-sm">
        <h4 className="font-medium text-text-primary">{t("diff_heading", { from, to })}</h4>
        {loosening ? <TonePill tone="amber">{t("diff_loosening")}</TonePill> : null}
      </div>
      {changes.length === 0 ? (
        <p className="text-sm text-text-muted">{t("diff_no_changes")}</p>
      ) : (
        <ul className="space-y-2">
          {changes.map((change, index) => (
            <ChangeEntry change={change} key={`${change.kind}-${change.step_id}-${change.assertion_id}-${index}`} />
          ))}
        </ul>
      )}
    </section>
  )
}

export function VersionsPanel({ monitorId }: { monitorId: number }) {
  const { t } = useT("monitors")
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "versions", monitorId], queryFn: () => fetchMonitorVersions(monitorId), staleTime: 30_000 })
  const [from, setFrom] = useState<number | null>(null)
  const [to, setTo] = useState<number | null>(null)
  const versions = query.data?.versions

  // Default to comparing the newest version with the one before it.
  useEffect(() => {
    if (!versions || versions.length < 2 || from !== null || to !== null) return
    setTo(versions[0].number)
    setFrom(versions[1].number)
  }, [versions, from, to])

  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError || !versions) return <Notice tone="danger">{t("versions_error_loading")}</Notice>

  return (
    <div className="space-y-4">
      <ul aria-label={t("versions_aria")} className="divide-y divide-border rounded-[var(--radius-panel)] border border-border bg-surface">
        {versions.map((version) => (
          <li className="flex flex-wrap items-center gap-2 px-4 py-2 text-sm" data-version={version.number} key={version.number}>
            <span className="font-medium text-text-primary">{t("version_label", { number: version.number })}</span>
            <VersionStatePills version={version} />
            <span className="text-xs text-text-muted">
              {t("version_changes", { count: version.changes_count })}
              {version.loosening_changes_count > 0 ? ` · ${t("version_loosening_changes", { count: version.loosening_changes_count })}` : ""}
            </span>
            {version.decision_reason ? <span className="text-xs text-text-muted">{version.decision_reason}</span> : null}
            <span className="ml-auto text-xs text-text-muted">
              <RelativeTimestamp value={version.created_at} />
            </span>
          </li>
        ))}
      </ul>

      {versions.length < 2 ? (
        <p className="text-sm text-text-muted">{t("versions_nothing_to_compare")}</p>
      ) : (
        <div className="space-y-3">
          <div className="flex flex-wrap items-center gap-3 text-sm">
            <VersionSelect label={t("diff_from")} value={from} versions={versions} onChange={setFrom} />
            <VersionSelect label={t("diff_to")} value={to} versions={versions} onChange={setTo} />
          </div>
          {from !== null && to !== null ? <VersionDiff from={from} monitorId={monitorId} to={to} /> : null}
        </div>
      )}
    </div>
  )
}

function VersionSelect({
  label,
  value,
  versions,
  onChange
}: {
  label: string
  value: number | null
  versions: VersionEntry[]
  onChange: (number: number) => void
}) {
  const { t } = useT("monitors")
  return (
    <label className="flex items-center gap-2">
      <span className="text-text-muted">{label}</span>
      <Select fullWidth={false} onChange={(event) => onChange(Number(event.target.value))} value={value ?? ""}>
        {versions.map((version) => (
          <option key={version.number} value={version.number}>
            {t("version_label", { number: version.number })}
            {version.pending ? ` (${t("approval_pending")})` : ""}
          </option>
        ))}
      </Select>
    </label>
  )
}
