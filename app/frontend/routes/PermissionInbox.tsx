import { useActionPublisher } from "../actions/ActionScope"
import { Modal } from "../components/Modal"
import { useAccessActions, identity } from "../actions/accessOwners"
import { keepPreviousData, useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useMemo, useRef, useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { batchDecidePermissionRequests, fetchPermissionRequests, type PermissionFilterOptions, type PermissionRequest } from "../api/permissionRequests"
import { FilterBar, filterTreeFromPayload, type FilterSchemaField } from "../components/FilterBar"
import { PageHeading } from "../components/Heading"
import { PanelMessage } from "../components/PanelMessage"
import { PermissionRequestCard } from "../components/PermissionRequestCard"
import { Input } from "../components/Input"
import { Select } from "../components/Select"
import { usePageTitle } from "../hooks/usePageTitle"
import { useT } from "../hooks/useT"
import { routePrefix, withRoutePrefix } from "../lib/routing"

export function PermissionInboxRoute() {
  const { t } = useT("settings")
  const [resolved, setResolved] = useState<number | null>(null)
  const location = useLocation()
  const inboxPath = withRoutePrefix("/permissions/inbox", routePrefix(location.pathname))
  const page = Math.max(1, Number(new URLSearchParams(location.search).get("page")) || 1)
  usePageTitle(t("approval_inbox.title"))
  const q = new URLSearchParams(location.search).get("q") || ""
  const query = useQuery({ queryKey: ["permission_requests", page, q], queryFn: () => fetchPermissionRequests(page, q), placeholderData: keepPreviousData })
  const optionsRef = useRef<PermissionFilterOptions | undefined>(undefined)
  if (query.data?.filter_options) optionsRef.current = query.data.filter_options
  const filterOptions = optionsRef.current
  const fields: FilterSchemaField[] = useMemo(() => {
    const field = (name: keyof PermissionFilterOptions): FilterSchemaField => ({
      field: name,
      label: t(`approval_inbox.filters.${name}`),
      bucket: "general",
      operators: ["is_one_of"],
      values: filterOptions?.[name] ?? []
    })
    return [field("state"), field("subject"), field("action"), field("effect"), field("origin_type")].filter((entry) => (entry.values?.length ?? 0) > 0)
  }, [t, filterOptions])
  const filterTree = useMemo(() => decodeFilterTree(location.search), [location.search])
  const requests = query.data?.requests ?? []
  const pending = requests.filter((request) => request.state === "pending")
  useActionPublisher(pending.length === 1 && !pending[0].group && pending[0].action_revision ? { current: identity("permission_request", pending[0]) } : {})
  const completed = requests.filter((request) => request.state !== "pending")
  return (
    <main className="mx-auto max-w-5xl space-y-5 p-6">
      <header>
        <PageHeading>{t("approval_inbox.title")}</PageHeading>
        <p className="mt-1 text-sm text-text-secondary">{t("approval_inbox.description")}</p>
      </header>
      <FilterBar filter={filterTree} filterSchema={fields} pathname={inboxPath} search={location.search} />
      {query.isError ? <PanelMessage tone="error">{t("approval_inbox.load_error")}</PanelMessage> : null}
      {resolved != null ? (
        <p role="status" className="text-sm text-text-secondary">
          {t("settings:approval_inbox.resolved", { count: resolved })}
        </p>
      ) : null}
      <RequestSection onResolved={setResolved} requests={pending} title={t("approval_inbox.pending_title")} />
      <RequestSection requests={completed} title={t("approval_inbox.history_title")} />
      {!query.isLoading && !requests.length ? <PanelMessage>{t("approval_inbox.empty")}</PanelMessage> : null}
      {query.data && query.data.pagination.total_pages > 1 ? (
        <nav aria-label={t("approval_inbox.pagination")} className="flex items-center justify-between text-sm">
          {page > 1 ? (
            <Link className="font-medium text-brand" to={pagePath(inboxPath, location.search, page - 1)}>
              {t("approval_inbox.previous")}
            </Link>
          ) : (
            <span />
          )}
          <span>{t("approval_inbox.page_of", { page, total: query.data.pagination.total_pages })}</span>
          {page < query.data.pagination.total_pages ? (
            <Link className="font-medium text-brand" to={pagePath(inboxPath, location.search, page + 1)}>
              {t("approval_inbox.next")}
            </Link>
          ) : (
            <span />
          )}
        </nav>
      ) : null}
    </main>
  )
}

function RequestSection({ requests, title, onResolved }: { requests: PermissionRequest[]; title: string; onResolved?: (count: number | null) => void }) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const [review, setReview] = useState<{ account: number; selection: string } | null>(null)
  const [selected, setSelected] = useState<number[]>([])
  const selectedRequests = requests.filter((request) => canSelect(request) && selected.includes(request.id))
  const durations = compatibleDurations(selectedRequests)
  const [duration, setDuration] = useState("invocation")
  const batchDuration = durations.includes(duration) ? duration : durations[0]
  const batch = useMutation({
    onMutate: () => onResolved?.(null),
    mutationFn: (decision: "approved" | "denied") =>
      batchDecidePermissionRequests(
        selectedRequests.map(({ id }) => id),
        decision,
        decision === "approved" ? batchDuration : undefined,
        undefined,
        reviewing ? { action_account: review.account, action_targets: selection } : undefined
      ),
    onSuccess: () => {
      setReview(null)
      setSelected([])
      void queryClient.invalidateQueries({ queryKey: ["permission_requests"] })
    }
  })
  const selection = selectedRequests.map((request) => identity("permission_request", request))
  const complete = selected.length > 0 && selected.length === selection.length && selection.every((target) => target.revision)
  useActionPublisher(complete ? { selection } : {})
  useAccessActions(
    complete
      ? [
          {
            key: "review",
            run: (account) => setReview({ account, selection: JSON.stringify(selection) }),
            blocked: batch.isPending ? t("access_actions.busy") : undefined
          }
        ]
      : []
  )
  const reviewing = complete && review?.selection === JSON.stringify(selection)
  const controls = selectedRequests.length ? (
    <div className="flex flex-wrap items-center gap-2">
      {durations.length ? (
        <Select aria-label={t("approval_inbox.duration")} fullWidth={false} onChange={(event) => setDuration(event.target.value)} value={batchDuration}>
          {durations.map((choice) => (
            <option key={choice} value={choice}>
              {t(`approval_inbox.durations.${choice}`, { defaultValue: choice })}
            </option>
          ))}
        </Select>
      ) : null}
      <button
        className="rounded bg-brand px-3 py-1.5 text-sm font-semibold text-on-brand"
        disabled={!durations.length || batch.isPending}
        onClick={() => batch.mutate("approved")}
      >
        {t("approval_inbox.approve_selected")}
      </button>
      <button
        className="rounded border border-danger px-3 py-1.5 text-sm font-semibold text-danger"
        disabled={batch.isPending}
        onClick={() => batch.mutate("denied")}
      >
        {t("approval_inbox.deny_selected")}
      </button>
    </div>
  ) : null
  if (!requests.length) return null
  return (
    <section className="space-y-3">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h2 className="text-lg font-semibold">{title}</h2>
        {reviewing ? null : controls}
        <Modal
          open={reviewing}
          onClose={() => setReview(null)}
          label={t("access_actions.review")}
          className="max-h-[90vh] w-full max-w-lg space-y-4 overflow-y-auto rounded-xl bg-surface p-5 shadow-lg [overflow-wrap:anywhere]"
        >
          <h2 className="text-lg font-semibold">{t("access_actions.review")}</h2>
          <ul className="max-h-80 space-y-2 overflow-y-auto">
            {selectedRequests.map((request) => (
              <li key={request.id} className="rounded border border-border p-2 text-sm">
                <strong>
                  #{request.id} · {request.presentation?.statement || request.purpose}
                </strong>
                <p>
                  {[request.presentation?.agent, request.presentation?.scope].filter(Boolean).join(" · ")}
                </p>
                {request.presentation?.consequences?.map((effect) => (
                  <p key={effect}>{effect}</p>
                ))}
              </li>
            ))}
          </ul>
          {batch.isError ? <PanelMessage tone="error">{t("approval_inbox.batch_changed")}</PanelMessage> : null}
          {controls}
          <button type="button" onClick={() => setReview(null)}>
            {t("permission_editor.cancel")}
          </button>
        </Modal>
      </div>
      <div className="space-y-4">
        {requests.map((request) => (
          <div className="flex items-start gap-3" key={request.id}>
            {canSelect(request) ? (
              <Input
                aria-label={t("approval_inbox.select_request", { purpose: request.purpose || request.id })}
                checked={selected.includes(request.id)}
                className="mt-5"
                fullWidth={false}
                onChange={() => setSelected((current) => (current.includes(request.id) ? current.filter((id) => id !== request.id) : [...current, request.id]))}
                type="checkbox"
              />
            ) : null}
            <div className="min-w-0 flex-1">
              <PermissionRequestCard onResolved={onResolved} request={request} />
            </div>
          </div>
        ))}
      </div>
    </section>
  )
}

function decodeFilterTree(search: string) {
  const encoded = new URLSearchParams(search).get("q")
  if (!encoded) return filterTreeFromPayload(null)
  try {
    const padded = `${encoded.replace(/-/g, "+").replace(/_/g, "/")}${"=".repeat((4 - (encoded.length % 4)) % 4)}`
    const bytes = Uint8Array.from(atob(padded), (character) => character.charCodeAt(0))
    return filterTreeFromPayload(JSON.parse(new TextDecoder().decode(bytes)))
  } catch {
    return filterTreeFromPayload(null)
  }
}

function canSelect(request: PermissionRequest) {
  return request.state === "pending" && request.actionable && !request.group && !request.executable && !request.grant_only
}

function compatibleDurations(requests: PermissionRequest[]) {
  const items = requests.flatMap((request) => request.items)
  return items.reduce<string[]>(
    (choices, item, index) => (index === 0 ? item.requested_durations : choices.filter((choice) => item.requested_durations.includes(choice))),
    []
  )
}

function pagePath(pathname: string, search: string, page: number) {
  const params = new URLSearchParams(search)
  params.set("page", String(page))
  return `${pathname}?${params}`
}
