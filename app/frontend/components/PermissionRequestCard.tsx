import { useAccessActions, identity, actionQuery } from "../actions/accessOwners"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useState } from "react"
import { Link } from "react-router-dom"
import {
  batchDecidePermissionRequests,
  decidePermissionRequest,
  dismissPermissionRequest,
  fetchPermissionRequest,
  smartDecidePermissionRequest,
  type PermissionRequest,
  type SmartPermissionOption
} from "../api/permissionRequests"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"
import { refreshApprovals } from "../lib/refreshApprovals"
import { Select } from "./Select"
import { PermissionDecisionSummary, permissionActionPhrase, type TechnicalDetail } from "./PermissionDecisionSummary"
import { LinkedPermissionRule, SmartPermissionActions } from "./SmartPermissionActions"

type CardProps = { request: PermissionRequest; jobId?: number; onResolved?: (count: number | null) => void }

export function PermissionRequestCard(props: CardProps) {
  const group = props.request.group
  return group ? <ReadGroup key={group.snapshot} group={group} {...props} /> : <IndividualRequest {...props} />
}

function ReadGroup({ request, group, onResolved }: CardProps & { group: NonNullable<PermissionRequest["group"]> }) {
  const { t } = useT("settings")
  const client = useQueryClient()
  const [expanded, setExpanded] = useState(false)
  const members = group.members
  const batch = useMutation({
    onMutate: () => onResolved?.(null),
    mutationFn: (decision: "approved" | "denied") =>
      batchDecidePermissionRequests(
        members.map((member) => member.id),
        decision,
        "invocation",
        group.snapshot
      ),
    onSettled: () => refreshApprovals(client)
  })
  const args = members.map((member) => member.items[0].arguments)
  const keys = [...new Set(args.flatMap((values) => Object.keys(values)))].filter((key) => new Set(args.map((values) => JSON.stringify(values[key]))).size > 1)
  return (
    <article className="min-w-0 space-y-3 rounded-xl border border-border bg-surface-raised p-3 [overflow-wrap:anywhere]">
      <PermissionDecisionSummary
        presentation={{ ...request.presentation, origin: undefined }}
        fallbackStatement={request.purpose || t("approval_inbox.fallback_purpose")}
      />
      <button
        type="button"
        className="w-full rounded-md border border-border p-2 text-left text-sm font-semibold text-brand"
        aria-expanded={expanded}
        onClick={() => setExpanded(!expanded)}
      >
        <span aria-hidden="true">{expanded ? "▾ " : "▸ "}</span>
        {t("approval_inbox.group", { count: members.length, origins: t("approval_inbox.origins", { count: group.origin_count }) })}
      </button>
      {expanded ? (
        <>
          {members.map((member, index) => (
            <section key={member.id} className="min-w-0 space-y-1">
              <h4 className="text-sm font-semibold">
                {member.origin?.label} · #{member.origin?.id}
              </h4>
              {keys.length ? (
                <dl className="text-xs text-text-secondary" aria-label={t("approval_inbox.differences")}>
                  {keys.map((key) => (
                    <div key={key} className="flex flex-wrap gap-x-2">
                      <dt className="font-medium">{key}</dt>
                      <dd className="min-w-0 font-mono">{JSON.stringify(args[index][key]) ?? "—"}</dd>
                    </div>
                  ))}
                </dl>
              ) : null}
              <IndividualRequest request={member} onResolved={onResolved} />
            </section>
          ))}
          <div className="flex flex-wrap gap-2">
            <button
              type="button"
              className="rounded-md bg-brand px-3 py-2 text-sm font-semibold text-on-brand"
              disabled={batch.isPending}
              onClick={() => batch.mutate("approved")}
            >
              {t("approval_inbox.allow_all", { count: members.length })}
            </button>
            <button
              type="button"
              className="rounded-md border border-danger px-3 py-2 text-sm font-semibold text-danger"
              disabled={batch.isPending}
              onClick={() => batch.mutate("denied")}
            >
              {t("approval_inbox.deny_all", { count: members.length })}
            </button>
          </div>
          {batch.error ? (
            <p role="alert" className="text-sm text-danger">
              {t("approval_inbox.batch_changed")}
            </p>
          ) : null}
        </>
      ) : null}
    </article>
  )
}

function IndividualRequest({ request, onResolved }: CardProps) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const needsDetail = request.items.some((item) => !("smart_option" in item))
  const detailQuery = useQuery({
    queryKey: ["permission_requests", "detail", request.id],
    queryFn: () => fetchPermissionRequest(request.id),
    enabled: needsDetail && request.state === "pending",
    staleTime: 5 * 60_000
  })
  const displayedRequest = needsDetail && request.state === "pending" ? (detailQuery.data?.request ?? request) : request
  const durationChoices = displayedRequest.items.reduce<string[]>(
    (choices, item, index) => (index === 0 ? item.requested_durations : choices.filter((choice) => item.requested_durations.includes(choice))),
    []
  )
  const [duration, setDuration] = useState(durationChoices[0] || "invocation")
  const refresh = () => refreshApprovals(queryClient)
  const decide = useMutation({
    mutationFn: (decision: "approved" | "denied") =>
      decidePermissionRequest(request.id, decision, decision === "approved" ? (request.executable ? "invocation" : duration) : undefined),
    onSettled: refresh
  })
  function decideIndividually(decision: "approved" | "denied") {
    onResolved?.(null)
    decide.mutate(decision)
  }
  const smartItem = displayedRequest.items.find((item) => item.smart_options?.length || item.smart_option)
  const smartDecide = useMutation({
    onMutate: () => onResolved?.(null),
    mutationFn: (option: SmartPermissionOption) => smartDecidePermissionRequest(request.id, smartItem!.id, option),
    onSuccess: ({ additional_resolved }) => onResolved?.(additional_resolved ?? 0),
    onSettled: refresh
  })
  const dismiss = useMutation({ mutationFn: () => dismissPermissionRequest(request.id), onSettled: refresh })
  const pending = displayedRequest.state === "pending" && displayedRequest.actionable
  const smartControls = pending && (smartItem || request.grant_only || request.executable)
  const failure = decide.error || dismiss.error
  const linkedAuthority = displayedRequest.items.find((item) => item.resulting_authority)?.resulting_authority

  const target = identity("permission_request", displayedRequest)
  const blocked = decide.isPending || smartDecide.isPending || dismiss.isPending ? t("access_actions.busy") : undefined
  const resolve = async (operation: Promise<unknown>) => {
    onResolved?.(null)
    await operation
  }
  useAccessActions(
    pending && target.revision
      ? [
          {
            key: "deny",
            target,
            blocked,
            run: (account) => resolve(decidePermissionRequest(request.id, "denied", undefined, actionQuery(account, target.revision)).finally(refresh))
          },
          {
            key: "dismiss",
            target,
            blocked,
            run: (account) => resolve(dismissPermissionRequest(request.id, actionQuery(account, target.revision)).finally(refresh))
          },
          ...(!request.grant_only && durationChoices.includes("invocation")
            ? [
                {
                  key: "approveOnce",
                  target,
                  blocked,
                  run: (account: number) =>
                    resolve(decidePermissionRequest(request.id, "approved", "invocation", actionQuery(account, target.revision)).finally(refresh))
                }
              ]
            : [])
        ]
      : []
  )

  const summary = displayedRequest.presentation ?? {}
  const technical: TechnicalDetail[] = displayedRequest.items.flatMap((item) => [
    [t("approval_inbox.capability"), [item.capability, item.operation].filter(Boolean).join(" · ")],
    [t("approval_inbox.resource_scope"), item.resource_scope],
    [t("approval_inbox.arguments"), item.arguments]
  ])

  return (
    <article
      className="min-w-0 max-w-full overflow-hidden rounded-xl border border-border bg-surface-raised p-4"
      data-testid={`permission-request-${request.id}`}
    >
      <div className="flex items-start justify-between gap-3">
        <div className="flex flex-wrap items-center gap-2">
          <span className="rounded bg-warning-surface px-2 py-0.5 text-xs font-medium text-warning-text">{t("approval_inbox.request_badge")}</span>
          <span className="text-xs text-text-muted">
            {request.checkpoint_state || t(`approval_inbox.states.${request.state}`, { defaultValue: request.state })}
          </span>
        </div>
        {request.origin?.type === "Job" ? (
          <Link className="shrink-0 text-xs font-medium text-brand hover:underline" to={`/jobs/${request.origin.id}`}>
            {t("approval_inbox.open_origin")}
          </Link>
        ) : null}
      </div>
      <div className="mt-2">
        <PermissionDecisionSummary
          fallbackStatement={request.purpose || t("approval_inbox.fallback_purpose")}
          headingLevel={2}
          presentation={summary}
          technical={technical}
        />
      </div>
      {smartControls ? (
        <div className="mt-3">
          <SmartPermissionActions
            actionTarget={pending && displayedRequest.items.length === 1 ? target : undefined}
            grantOnly={request.grant_only}
            onResolved={onResolved}
            busy={decide.isPending || smartDecide.isPending}
            error={smartDecide.error || decide.error}
            onAllowOnce={() => {
              smartDecide.reset()
              decideIndividually("approved")
            }}
            onConfirm={(option) => smartDecide.mutate(option)}
            onDeny={() => {
              smartDecide.reset()
              decideIndividually("denied")
            }}
            onCustomized={(decision) => {
              smartDecide.reset()
              decide.mutate(decision)
            }}
            actionPhrase={permissionActionPhrase(smartItem?.presentation?.statement || summary.statement)}
            option={smartItem?.smart_option}
            options={smartItem?.smart_options}
            request={smartItem ? { requestId: request.id, itemId: smartItem.id } : undefined}
          />
        </div>
      ) : pending ? (
        <div className="mt-3 flex flex-wrap items-center gap-2 border-t border-border pt-3">
          {durationChoices.length ? (
            <Select aria-label={t("approval_inbox.duration")} fullWidth={false} onChange={(event) => setDuration(event.target.value)} value={duration}>
              {durationChoices.map((choice) => (
                <option key={choice} value={choice}>
                  {t(`approval_inbox.durations.${choice}`, { defaultValue: choice })}
                </option>
              ))}
            </Select>
          ) : null}
          <button
            className="rounded-md bg-brand px-3 py-1.5 text-sm font-semibold text-on-brand"
            disabled={decide.isPending}
            onClick={() => decideIndividually("approved")}
          >
            {t("approval_inbox.approve")}
          </button>
          <button
            className="rounded-md border border-danger px-3 py-1.5 text-sm font-semibold text-danger"
            disabled={decide.isPending}
            onClick={() => decideIndividually("denied")}
          >
            {t("approval_inbox.deny")}
          </button>
        </div>
      ) : request.actionable ? (
        <button className="mt-3 text-xs font-medium text-text-secondary hover:underline" onClick={() => dismiss.mutate()}>
          {t("approval_inbox.dismiss")}
        </button>
      ) : null}
      {linkedAuthority ? (
        <div className="mt-2">
          <LinkedPermissionRule authority={linkedAuthority} />
        </div>
      ) : null}
      {failure && !smartControls ? <p className="mt-2 text-xs text-danger">{errorMessage(failure, t("approval_inbox.action_error"))}</p> : null}
    </article>
  )
}
