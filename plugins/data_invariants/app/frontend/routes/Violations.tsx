import { useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { FilterBar } from "@app/components/FilterBar"
import { Button, Notice, Section, Select, Text, Textarea, TonePill } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { root, useAction } from "./Editor"

const decisions = ["acknowledged", "waived", "accepted_legacy", "prevention_claimed"]
const list = root + "/violations"
type Episode = {
  id: number
  identity: number
  generation: number
  rule_id: number
  rule_name?: string
  disposition: string | null
  first_detected_at: string
  last_detected_at: string
  resolved_at: string | null
  detection_count: number
  prior_claim: number | null
  suspended: boolean
  unknown: boolean
}
type Evidence = Record<string, string | null>
type Detail = Episode & {
  can_view_rule: boolean
  checks: boolean
  decide: boolean
  recheck_version: number | null
  disposition_at: string | null
  disposition_reason: string | null
  evidence: Evidence
  basis?: string
  resolution_check?: number
}
export type ViolationPayload = {
  violations?: Episode[]
  filter?: Record<string, unknown>
  violation?: Detail
  occurrences?: { id: number; check_id: number | null; detected_at: string; evidence: Evidence; changed: boolean | null }[]
  episodes?: Episode[]
  jobs?: { job_id: number; job_ref: string; operator_instructions?: { requested_outcome: string; version_number: number } }[]
  related_before?: number
  jobs_before?: number
}

function time(value: string) {
  return (
    <time dateTime={value} title={value}>
      {new Date(value).toLocaleString()}
    </time>
  )
}

function Summary({ row }: { row: Episode }) {
  const { t } = useT("data_invariants")
  return (
    <div className="grid min-w-0 gap-2 break-words border-b border-border py-3">
      <div className="flex flex-wrap items-baseline gap-x-4 gap-y-1">
        <Link to={list + "/" + row.id}>
          <strong>{t("episode", row)}</strong>
        </Link>
        <Text muted>{t("stable", row)}</Text>
        {row.rule_name && <Link to={root + "/rules/" + row.rule_id}>{row.rule_name}</Link>}
        <TonePill tone={row.resolved_at ? "green" : "red"}>{t(row.resolved_at ? "resolved" : "open")}</TonePill>
        {row.disposition && <TonePill tone="blue">{t(row.disposition)}</TonePill>}
        {row.id !== row.identity && <TonePill tone="amber">{t("recurrence")}</TonePill>}
      </div>
      <div className="flex flex-wrap gap-x-5 gap-y-1">
        <Text>
          {t("first")} {time(row.first_detected_at)}
        </Text>
        <Text>
          {t("last")} {time(row.last_detected_at)}
        </Text>
        <Text>{t("detections", row)}</Text>
      </div>
      {row.prior_claim && (
        <Notice tone="warning">
          <Link to={list + "/" + row.prior_claim}>{t("afterClaim", { id: row.prior_claim })}</Link>
        </Notice>
      )}
      {(row.suspended || row.unknown) && (
        <Notice tone="warning">
          {t(row.suspended ? "suspended" : "unknownCheck")} · {t("unknown")}
        </Notice>
      )}
    </div>
  )
}

export function ViolationList({ data }: { data: ViolationPayload }) {
  const { t } = useT("data_invariants")
  const { pathname, search } = useLocation()
  const params = new URLSearchParams(search)
  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>{t("violation_count")}</Section.Title>
      </Section.Header>
      <div className="grid min-w-0 grid-cols-1 gap-3">
        {params.has("rule_id") && (
          <Link to={root + "/rules/" + params.get("rule_id")}>
            {t("rules")} #{params.get("rule_id")}
          </Link>
        )}
        {params.has("check_id") && (
          <Link to={root + "/checks/" + params.get("check_id")}>
            {t("history")} #{params.get("check_id")}
          </Link>
        )}
        <FilterBar
          pathname={pathname}
          search={search}
          legacyFilterKeys={["before_id"]}
          filter={data.filter}
          filterSchema={[
            { field: "search", label: t("findEpisode"), bucket: "string", operators: ["contains"], free_text_search: true, wrap_chip: true },
            {
              field: "status",
              wrap_chip: true,
              label: t("status"),
              bucket: "enum",
              operators: ["is"],
              values: ["open", "resolved", ...decisions].map((value) => ({ value, label: t(value) }))
            }
          ]}
        />
        {data.violations?.map((row) => (
          <Summary key={row.id} row={row} />
        ))}
        {!data.violations?.length && <Text muted>{t("none")}</Text>}
      </div>
    </Section.Root>
  )
}

function Controls({ record }: { record: Detail }) {
  const { t } = useT("data_invariants")
  const [decision, setDecision] = useState("")
  const [reason, setReason] = useState("")
  const action = useAction()
  const path = "/violations/" + record.id
  return (
    <div className="grid gap-3">
      {record.decide && (
        <>
          <label>
            {t("decision")}
            <Select value={decision} onChange={(e) => setDecision(e.target.value)}>
              <option value="">{t("choose")}</option>
              {decisions.map((value) => (
                <option key={value} value={value}>
                  {t(value)}
                </option>
              ))}
            </Select>
          </label>
          <label>
            {t("reason")}
            <Textarea value={reason} maxLength={4096} onChange={(e) => setReason(e.target.value)} />
          </label>
          <Text muted>{t("decisionHint")}</Text>
          <div>
            <Button
              variant="primary"
              disabled={action.isPending || !decision || !reason.trim()}
              onClick={() => action.mutate({ path: path + "/disposition", body: { decision, reason: reason.trim() } })}
            >
              {t("recordDecision")}
            </Button>
          </div>
        </>
      )}
      {record.recheck_version && (
        <div className="flex flex-wrap items-center gap-3">
          <Button
            variant="secondary"
            disabled={action.isPending}
            onClick={() => action.mutate({ path: path + "/recheck", body: { version_id: record.recheck_version } })}
          >
            {t("recheck")}
          </Button>
          <Text muted>{t("recheckHint")}</Text>
        </div>
      )}
      {(action.isError || action.data?.status) && <Notice tone="danger">{t("error")}</Notice>}
      {action.data?.state && (
        <Notice>
          {t("history")} · {t(action.data.state)} {action.data.check_id && <Link to={root + "/checks/" + action.data.check_id}>#{action.data.check_id}</Link>}
        </Notice>
      )}
    </div>
  )
}

export function ViolationDetail({ data, record }: { data: ViolationPayload; record: Detail }) {
  const { t } = useT("data_invariants")
  const { pathname, search } = useLocation()
  function older(key: string, cursor?: number) {
    if (!cursor) return null
    const params = new URLSearchParams(search)
    params.set(key, String(cursor))
    return <Link to={pathname + "?" + params}>{t("older")}</Link>
  }
  return (
    <>
      <Section.Root>
        <div className="grid min-w-0 gap-3 break-words">
          <div className="flex flex-wrap gap-4">
            <Link to={list}>{t("violation_count")}</Link>
            {record.can_view_rule && (
              <Link to={root + "/rules/" + record.rule_id}>
                {t("rules")} #{record.rule_id}
              </Link>
            )}
            {record.checks && <Link to={root + "/checks?rule_id=" + record.rule_id}>{t("checks")}</Link>}
          </div>
          <Summary row={record} />
          {record.resolved_at && (
            <Text>
              {t("resolved")} {time(record.resolved_at)} · {t(record.basis ?? "unknown")}{" "}
              {record.resolution_check && <Link to={root + "/checks/" + record.resolution_check}>#{record.resolution_check}</Link>}
            </Text>
          )}
          {record.disposition_at && (
            <Text>
              {t("reason")} · {time(record.disposition_at)} · {record.disposition_reason}
            </Text>
          )}
          <Text>
            {t("currentEvidence")} <code>{JSON.stringify(record.evidence)}</code>
          </Text>
          <Controls record={record} />
        </div>
      </Section.Root>
      {!!data.jobs?.length && (
        <Section.Root>
          <Section.Header>
            <Section.Title>{t("linkedJobs")}</Section.Title>
          </Section.Header>
          <div className="flex flex-wrap gap-4">
            {data.jobs.map((job) => (
              <div key={job.job_id}>
                <Link to={"/jobs/" + job.job_id}>{job.job_ref}</Link>
                {job.operator_instructions && (
                  <Text muted>
                    {t("instructionLabel", { outcome: t(job.operator_instructions.requested_outcome), version: job.operator_instructions.version_number })}
                  </Text>
                )}
              </div>
            ))}
            {older("jobs_before", data.jobs_before)}
          </div>
        </Section.Root>
      )}
      {!!data.episodes?.length && (
        <Section.Root>
          <Section.Header>
            <Section.Title>{t("related")}</Section.Title>
          </Section.Header>
          {data.episodes.map((row) => (
            <Summary key={row.id} row={row} />
          ))}
          {older("related_before", data.related_before)}
        </Section.Root>
      )}
      <Section.Root>
        <Section.Header>
          <Section.Title>{t("occurrences")}</Section.Title>
        </Section.Header>
        {data.occurrences?.map((event) => (
          <div key={event.id} className="grid min-w-0 gap-2 border-b border-border py-3">
            <div className="flex flex-wrap gap-3">
              {time(event.detected_at)}
              {event.check_id && (
                <Link to={root + "/checks/" + event.check_id}>
                  {t("history")} #{event.check_id}
                </Link>
              )}
              {event.changed && <strong>{t("changed")}</strong>}
            </div>
            <code className="break-all">{JSON.stringify(event.evidence)}</code>
          </div>
        ))}
        {!data.occurrences?.length && <Text muted>{t("none")}</Text>}
      </Section.Root>
    </>
  )
}
