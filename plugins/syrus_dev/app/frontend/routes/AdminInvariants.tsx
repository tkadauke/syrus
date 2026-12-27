import { useQuery } from "@tanstack/react-query"
import { fetchAdminInvariants, type InvariantViolationRow, type ReconcilerSampleEvent } from "../api/adminInvariants"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import {
  Button,
  CodeSurface,
  DataTable,
  DescriptionList,
  LinkText,
  Notice,
  Page,
  Pill,
  Section,
  Stack,
  Surface,
  Text,
  type SemanticTone
} from "@app/components/ui"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useT } from "@app/hooks/useT"
import { errorMessage } from "@app/lib/errorMessage"

// Open invariant violations with their evidence, plus recently resolved ones.
// Not a filterable list (the open set is normally a handful of rows and the
// resolved tail is bounded server-side), so it has no FilterBar and no
// SmartFolder persistence.
export function AdminInvariants() {
  const { t } = useT("syrus_dev")
  usePageTitle(t("page_title_invariants"))
  const query = useQuery({ queryKey: ["admin", "syrus_dev", "invariant_violations"], queryFn: fetchAdminInvariants })
  const payload = query.data
  const live = payload?.open.filter((violation) => violation.sighting?.freshness !== "historical") ?? []
  const historical = payload?.open.filter((violation) => violation.sighting?.freshness === "historical") ?? []

  return (
    <Page.Root aria-label={t("invariants.aria")} size="wide">
      <Page.Header>
        <Page.HeadingGroup>
          <Page.Title>{t("invariants.heading")}</Page.Title>
          <Page.Description>{t("invariants.description")}</Page.Description>
        </Page.HeadingGroup>
        <Page.Actions>
          <Button disabled={query.isFetching} onClick={() => void query.refetch()} variant="secondary">
            {query.isFetching ? t("invariants.refreshing") : t("invariants.refresh")}
          </Button>
        </Page.Actions>
      </Page.Header>

      {query.isPending ? <Text muted>{t("invariants.loading")}</Text> : null}
      {query.isError ? <Notice tone="danger">{errorMessage(query.error, t("invariants.error_load"))}</Notice> : null}
      {payload ? (
        <Stack gap="lg">
          <Text muted>{t("invariants.summary", { open: payload.open.length, live: live.length, historical: historical.length })}</Text>
          <Section.Root aria-label={t("invariants.open_heading")}>
            <Section.Header>
              <Section.Title>{t("invariants.open_heading")}</Section.Title>
            </Section.Header>
            <Section.Body padding="sm">
              {payload.open.length === 0 ? (
                <Text muted>{t("invariants.open_empty")}</Text>
              ) : (
                <Stack gap="md">
                  {[...live, ...historical].map((violation) => (
                    <OpenViolation key={violation.id} violation={violation} />
                  ))}
                </Stack>
              )}
            </Section.Body>
          </Section.Root>
          <ResolvedViolations violations={payload.resolved} />
        </Stack>
      ) : null}
    </Page.Root>
  )
}

export default AdminInvariants

function OpenViolation({ violation }: { violation: InvariantViolationRow }) {
  const { t } = useT("syrus_dev")
  return (
    <Surface aria-label={violation.title} data-violation-id={violation.id} padding="md" role="article" variant="panel">
      <Stack gap="sm">
        <div className="flex flex-wrap items-center gap-2">
          <SeverityPill severity={violation.severity} />
          <FreshnessPill violation={violation} />
          <Text as="h3" variant="heading-sm">
            {violation.title}
          </Text>
          <Text variant="mono" muted>
            {violation.invariant}
          </Text>
        </div>
        <Text>{violation.message}</Text>
        <SightingNotice violation={violation} />
        <DescriptionList.Root density="compact">
          <DescriptionList.Item label={t("invariants.subject")}>
            <SubjectLink violation={violation} />
          </DescriptionList.Item>
          <DescriptionList.Item label={t("invariants.first_detected")}>
            <RelativeTimestamp value={violation.first_detected_at} />
          </DescriptionList.Item>
          <DescriptionList.Item label={t("invariants.last_detected")}>
            <RelativeTimestamp value={violation.last_detected_at} />
          </DescriptionList.Item>
          <DescriptionList.Item label={t("invariants.detections")}>{violation.detection_count}</DescriptionList.Item>
        </DescriptionList.Root>
        {violation.sample_events.length > 0 ? <SampleEvents events={violation.sample_events} /> : null}
        <details>
          <summary className="cursor-pointer text-sm font-medium text-text-secondary">{t("invariants.details")}</summary>
          <CodeSurface className="mt-2" code={JSON.stringify(violation.details, null, 2)} copyLabel={t("invariants.copy_details")} lang="json" />
        </details>
      </Stack>
    </Surface>
  )
}

function SightingNotice({ violation }: { violation: InvariantViolationRow }) {
  const { t } = useT("syrus_dev")
  const sighting = violation.sighting
  if (!sighting) return null

  const hours = Math.round((violation.window_seconds ?? 0) / 3600)
  if (sighting.freshness === "happening_now") {
    return (
      <Notice data-sighting="happening_now" title={t("invariants.happening_now")} tone="danger">
        {t("invariants.last_seen")} <RelativeTimestamp value={sighting.last_seen_at} />. {t("invariants.happening_now_hint")}
      </Notice>
    )
  }

  return (
    <Notice data-sighting="historical" title={t("invariants.historical")} tone="neutral">
      {t("invariants.last_seen")} <RelativeTimestamp value={sighting.last_seen_at} />, {t(`invariants.repair.${sighting.repair}`)}.{" "}
      {t("invariants.historical_hint", { hours })} <RelativeTimestamp value={sighting.clears_at} />.
    </Notice>
  )
}

function FreshnessPill({ violation }: { violation: InvariantViolationRow }) {
  const { t } = useT("syrus_dev")
  if (!violation.sighting) return <Pill tone="info">{t("invariants.current_state")}</Pill>
  if (violation.sighting.freshness === "historical") return <Pill tone="neutral">{t("invariants.historical")}</Pill>
  return <Pill tone="danger">{t("invariants.happening_now")}</Pill>
}

function SeverityPill({ severity }: { severity: string }) {
  const { t } = useT("syrus_dev")
  const tone: SemanticTone = severity === "critical" ? "danger" : "warning"
  return <Pill tone={tone}>{t(`invariants.severity.${severity === "critical" ? "critical" : "warning"}`)}</Pill>
}

function SampleEvents({ events }: { events: ReconcilerSampleEvent[] }) {
  const { t } = useT("syrus_dev")
  return (
    <Stack gap="xs">
      <Text variant="label">{t("invariants.sample_events")}</Text>
      <DataTable.Root aria-label={t("invariants.sample_events")} density="compact">
        <DataTable.Header>
          <DataTable.Row>
            <DataTable.HeadCell>{t("invariants.event_time")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("invariants.event_type")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("invariants.event_repair")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("invariants.event_job")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("invariants.event_workflow")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("invariants.event_work_units")}</DataTable.HeadCell>
            <DataTable.HeadCell>{t("invariants.event_message")}</DataTable.HeadCell>
          </DataTable.Row>
        </DataTable.Header>
        <DataTable.Body>
          {events.map((event) => (
            <DataTable.Row key={event.id}>
              <DataTable.Cell className="whitespace-nowrap">
                <RelativeTimestamp value={event.occurred_at} />
              </DataTable.Cell>
              <DataTable.Cell>{event.event_type}</DataTable.Cell>
              <DataTable.Cell>{[event.repair_action, event.repair_status].filter(Boolean).join(" · ") || "-"}</DataTable.Cell>
              <DataTable.Cell>{event.job_id ? <LinkText to={`/jobs/${event.job_id}`}>{event.job_id}</LinkText> : "-"}</DataTable.Cell>
              <DataTable.Cell>
                {event.workflow_id ? (
                  event.job_id ? (
                    <LinkText to={`/jobs/${event.job_id}?tab=workflows#workflow-${event.workflow_id}`}>{event.workflow_id}</LinkText>
                  ) : (
                    event.workflow_id
                  )
                ) : (
                  "-"
                )}
              </DataTable.Cell>
              <DataTable.Cell>
                {event.work_unit_ids.length > 0 ? (
                  <LinkText to={event.job_id ? `/admin/work_units?job_id=${event.job_id}` : "/admin/work_units"}>{event.work_unit_ids.join(", ")}</LinkText>
                ) : (
                  "-"
                )}
              </DataTable.Cell>
              <DataTable.Cell>{event.message}</DataTable.Cell>
            </DataTable.Row>
          ))}
        </DataTable.Body>
      </DataTable.Root>
    </Stack>
  )
}

function ResolvedViolations({ violations }: { violations: InvariantViolationRow[] }) {
  const { t } = useT("syrus_dev")
  return (
    <Section.Root aria-label={t("invariants.resolved_heading")}>
      <Section.Header>
        <Section.Title>{t("invariants.resolved_heading")}</Section.Title>
      </Section.Header>
      <Section.Body padding="sm">
        {violations.length === 0 ? (
          <Text muted>{t("invariants.resolved_empty")}</Text>
        ) : (
          <DataTable.Root aria-label={t("invariants.resolved_heading")} density="compact">
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("invariants.invariant")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("invariants.severity_label")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("invariants.subject")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("invariants.first_detected")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("invariants.resolved_at")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("invariants.message")}</DataTable.HeadCell>
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {violations.map((violation) => (
                <DataTable.Row key={violation.id}>
                  <DataTable.Cell>{violation.title}</DataTable.Cell>
                  <DataTable.Cell>
                    <SeverityPill severity={violation.severity} />
                  </DataTable.Cell>
                  <DataTable.Cell>
                    <SubjectLink violation={violation} />
                  </DataTable.Cell>
                  <DataTable.Cell className="whitespace-nowrap">
                    <RelativeTimestamp value={violation.first_detected_at} />
                  </DataTable.Cell>
                  <DataTable.Cell className="whitespace-nowrap">
                    <RelativeTimestamp value={violation.resolved_at} />
                  </DataTable.Cell>
                  <DataTable.Cell>{violation.message}</DataTable.Cell>
                </DataTable.Row>
              ))}
            </DataTable.Body>
          </DataTable.Root>
        )}
      </Section.Body>
    </Section.Root>
  )
}

function SubjectLink({ violation }: { violation: InvariantViolationRow }) {
  const label = subjectLabel(violation)
  const path = subjectPath(violation)
  return path ? <LinkText to={path}>{label}</LinkText> : <>{label}</>
}

// A formal coverage item is named by a string id the integer subject_id
// column cannot hold; the invariant records the real id in its details.
export function subjectLabel(violation: Pick<InvariantViolationRow, "subject_type" | "subject_id" | "details">): string {
  const itemId = violation.details?.item_id
  if (violation.subject_type === "FormalCoverageItem" && typeof itemId === "string" && itemId) return `${violation.subject_type} ${itemId}`
  return `${violation.subject_type} ${violation.subject_id ?? ""}`.trim()
}

export function subjectPath(violation: Pick<InvariantViolationRow, "subject_type" | "subject_id" | "affected_ids">): string | null {
  const id = violation.subject_id
  if (id == null || id === "") return null
  const jobId = violation.affected_ids?.job_ids?.[0]
  switch (violation.subject_type) {
    case "Job":
      return `/jobs/${id}`
    case "Epic":
      return `/epics/${id}`
    case "Workflow":
      return jobId ? `/jobs/${jobId}?tab=workflows#workflow-${id}` : null
    case "WorkUnit":
      return jobId ? `/admin/work_units?job_id=${jobId}` : "/admin/work_units"
    default:
      return null
  }
}
