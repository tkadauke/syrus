import { useAccessActions } from "../actions/accessOwners"
import { useEffect, useId, useRef, useState } from "react"
import { Link } from "react-router-dom"
import { ApiError } from "../api/client"
import type { SmartPermissionBreadth, SmartPermissionOption } from "../api/permissionRequests"
import { previewRuleDraftFromRequest } from "../api/permissionRuleDrafts"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"
import { Input } from "./Input"
import { Modal } from "./Modal"
import { hubRuleLink, PermissionRuleEditor } from "./PermissionRuleEditor"
import { Select } from "./Select"

const BUTTON = "min-w-[5.5rem] flex-1 rounded-md px-3 py-2 text-sm font-semibold disabled:opacity-60 sm:flex-none motion-reduce:transition-none"

const EDITOR_PANEL = "max-h-[90vh] w-full max-w-2xl overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-4 shadow-[var(--shadow-panel)] sm:p-5"

export const SMART_CUSTOMIZE_PATH = "/settings/permissions"

const BREADTH_ORDER: SmartPermissionBreadth[] = ["resource", "tool", "family"]
const DURATION_ORDER: SmartPermissionOption["duration"][] = ["chat_session", "job", "permanent"]
const optionKey = (option: SmartPermissionOption) => `${option.duration}:${option.breadth ?? "resource"}`
// Narrowest, shortest-lived grants first so the safest choice leads the list.
const sortOptions = (list: SmartPermissionOption[]) =>
  [...list].sort(
    (a, b) =>
      DURATION_ORDER.indexOf(a.duration) - DURATION_ORDER.indexOf(b.duration) ||
      BREADTH_ORDER.indexOf(a.breadth ?? "resource") - BREADTH_ORDER.indexOf(b.breadth ?? "resource")
  )

/**
 * The compact decision row shared by chat authorization cards and the approval
 * inbox: Allow once, the adaptive scoped action, "More options" and Deny.
 * "More options" picks how long (this chat, this job, forever) and how broadly
 * (this resource, the whole tool, the whole family) from the combinations the
 * descriptor permits. Choosing one opens an inline preview with Confirm, Back
 * and Customize.
 */
export function SmartPermissionActions({
  actionTarget,
  initialAction,
  openSmartRequest,
  option,
  options,
  busy,
  error,
  grantOnly,
  onResolved,
  onAllowOnce,
  onDeny,
  onConfirm,
  onStale,
  customizeTo = SMART_CUSTOMIZE_PATH,
  request,
  onCustomized,
  actionPhrase
}: {
  actionTarget?: import("../actions/types").Target
  initialAction?: "draft" | "similar"
  openSmartRequest?: (key: "draft" | "similar", target: import("../actions/types").Target, signal: AbortSignal) => Promise<boolean>
  option: SmartPermissionOption | null | undefined
  options?: SmartPermissionOption[]
  busy: boolean
  error: unknown
  grantOnly?: boolean
  onResolved?: (count: number) => void
  onAllowOnce: () => void
  onDeny: () => void
  onConfirm: (option: SmartPermissionOption) => void
  onStale?: () => void
  customizeTo?: string
  /** The exact pending call; enables the in-card fine-grained rule editor. */
  request?: { requestId: number; itemId: number }
  /** Called after a customized rule is saved, with the decision it implies for this call. */
  onCustomized?: (decision: "approved" | "denied") => void
  /** Plain-language action ("capture a screenshot") used to word remembered scopes. */
  actionPhrase?: string | null
}) {
  const { t } = useT("settings")
  const headingId = useId()
  const headingRef = useRef<HTMLHeadingElement>(null)
  const [selectedOption, setSelectedOption] = useState<SmartPermissionOption | null>(null)
  const [previewing, setPreviewing] = useState(false)
  const [customizing, setCustomizing] = useState(false)
  // The prefix an operator is editing, and whatever went wrong re-previewing it.
  const [prefix, setPrefix] = useState<string | null>(null)
  const [prefixError, setPrefixError] = useState<string | null>(null)
  const [resolvingPrefix, setResolvingPrefix] = useState(false)
  const prefixId = useId()
  const customizeRef = useRef<HTMLButtonElement>(null)
  const scopeRef = useRef<HTMLSelectElement>(null)
  const stale = error instanceof ApiError && error.status === 409
  const staleHandled = useRef(false)

  // A stale preview must never be confirmable: return to the actions and let
  // the parent reload the current request.
  useEffect(() => {
    if (stale && !staleHandled.current) {
      staleHandled.current = true
      setPreviewing(false)
      onStale?.()
    }
    if (!stale) staleHandled.current = false
  }, [stale, onStale])
  useEffect(() => {
    if (previewing) headingRef.current?.focus()
  }, [previewing])
  useEffect(() => {
    setPrefixError(null)
    setPrefix(previewing ? (selectedOption?.prefix?.value ?? null) : null)
  }, [previewing, selectedOption])
  useEffect(() => {
    if (!(options?.length || option)) setPreviewing(false)
  }, [option, options])

  const leavePreview = () => {
    setPreviewing(false)
    // Return focus to the control that opened the preview.
    requestAnimationFrame(() => scopeRef.current?.focus())
  }
  // Confirming an edited prefix writes a different rule than the one previewed,
  // so its digest is fetched for that exact prefix rather than reused. Leaving
  // the suggestion untouched keeps the digest already in hand.
  const confirm = async (candidate: SmartPermissionOption) => {
    const edited = prefix?.trim()
    if (candidate.prefix && edited && prefixDigest) {
      onConfirm({ ...candidate, digest: prefixDigest, prefix: { ...candidate.prefix, value: edited } })
      return
    }
    if (!candidate.prefix || !edited || edited === candidate.prefix.value) {
      onConfirm(candidate.prefix && edited ? { ...candidate, prefix: { ...candidate.prefix, value: edited } } : candidate)
      return
    }
    if (!request) return
    setPrefixError(null)
    setResolvingPrefix(true)
    try {
      const { preview } = await previewRuleDraftFromRequest(request.requestId, request.itemId, candidate.duration, "allow", edited)
      if (!preview.valid || !preview.digest) {
        setPrefixError(preview.errors?.[0]?.message || t("permission_smart.prefix_invalid"))
        return
      }
      onConfirm({ ...candidate, digest: preview.digest, prefix: { ...candidate.prefix, value: edited } })
    } catch (caught) {
      setPrefixError(errorMessage(caught, t("permission_smart.prefix_invalid")))
    } finally {
      setResolvingPrefix(false)
    }
  }

  const failure = error ? (stale ? t("permission_smart.stale") : errorMessage(error, t("permission_smart.error"))) : null
  const availableOptions = sortOptions(options?.length ? options : option ? [option] : [])
  const [picker, setPicker] = useState<{ key: "draft" | "similar"; revision: string } | null>(
    initialAction && actionTarget ? { key: initialAction, revision: actionTarget.revision } : null
  )
  const cancelPicker = () => setPicker(null)
  const choosing = picker && picker.revision === actionTarget?.revision
  useAccessActions(
    actionTarget?.revision && request && availableOptions.length && !customizing && !choosing
      ? (["similar", "draft"] as const)
          .filter((key) => !grantOnly || key === "similar")
          .map((key) => ({
            key,
            target: actionTarget,
            openRequest: openSmartRequest ? (target, _account, signal) => openSmartRequest(key, target, signal) : undefined,
            blocked: busy ? t("access_actions.busy") : undefined,
            run: () => setPicker({ key, revision: actionTarget.revision })
          }))
      : []
  )
  const activeOption = selectedOption
  const [estimate, setEstimate] = useState<number | null>(null)
  const [estimateError, setEstimateError] = useState<string | null>(null)
  const [prefixDigest, setPrefixDigest] = useState<string | null>(null)
  const requestId = request?.requestId
  const itemId = request?.itemId
  const needsEstimate = Boolean(previewing && request && activeOption?.draft.duration)
  useEffect(() => {
    setEstimate(null)
    setEstimateError(null)
    setPrefixDigest(null)
    if (!needsEstimate || !requestId || !itemId || !activeOption) return
    let current = true
    void previewRuleDraftFromRequest(requestId, itemId, activeOption.duration, "allow", prefix?.trim(), activeOption.breadth)
      .then(({ preview }) => {
        if (!current) return
        setEstimate(preview.additional_matches ?? 0)
        if (prefix?.trim()) setPrefixDigest(preview.digest)
      })
      .catch((caught) => {
        // handled-error-expected: draft validation blocks confirmation until the scope is valid.
        if (current) setEstimateError(errorMessage(caught, t("permission_smart.error")))
      })
    return () => {
      current = false
    }
  }, [needsEstimate, requestId, itemId, activeOption, prefix, t])
  const label = activeOption ? rememberLabel(activeOption) : ""

  function rememberLabel(candidate: SmartPermissionOption) {
    const what = actionPhrase || ""
    if (candidate.prefix) return t(`permission_smart.remember.prefix.${candidate.duration}`, { prefix: candidate.prefix.value })
    const breadth = candidate.breadth ?? "resource"
    if (breadth !== "resource") return t(`permission_smart.remember.${breadth}.${candidate.duration}`)
    return what ? t(`permission_smart.remember.action.${candidate.duration}`, { action: what }) : t(`permission_smart.remember.generic.${candidate.duration}`)
  }

  if (choosing) {
    const choices = (
      <>
        <h3 className="font-semibold">{t("access_actions." + picker.key)}</h3>
        <p className="mt-2 text-sm text-text-secondary">{actionPhrase}</p>
        <div className="my-4 grid gap-2">
          {availableOptions.map((candidate) => (
            <button
              type="button"
              key={optionKey(candidate)}
              disabled={busy}
              className="rounded-md border border-border p-3 text-left text-sm hover:bg-surface-subtle"
              onClick={() => {
                setPicker(null)
                setSelectedOption(candidate)
                setPrefix(candidate.prefix?.value ?? null)
                setPreviewing(picker.key === "similar")
                setCustomizing(picker.key === "draft")
              }}
            >
              {rememberLabel(candidate)}
            </button>
          ))}
        </div>
      </>
    )
    if (initialAction) return choices
    return (
      <Modal open onClose={cancelPicker} className={EDITOR_PANEL} label={t("access_actions." + picker.key)}>
        {choices}
        <button type="button" className="text-sm text-text-secondary" onClick={cancelPicker}>
          {t("permission_editor.cancel")}
        </button>
      </Modal>
    )
  }

  return (
    <div className="space-y-2" data-testid="smart-permission-actions">
      {previewing && activeOption ? (
        <section
          aria-busy={busy}
          aria-labelledby={headingId}
          className="space-y-2 border-t border-border pt-3 text-sm"
          onKeyDown={(event) => {
            if (event.key === "Escape" && !busy) {
              event.stopPropagation()
              leavePreview()
            }
          }}
          role="group"
        >
          <h4 className="text-sm font-semibold text-text-primary outline-none" id={headingId} ref={headingRef} tabIndex={-1}>
            {label}
          </h4>
          <p className="text-xs font-medium text-text-muted">{t("permission_smart.remembered_intro")}</p>
          <dl className="grid gap-x-3 gap-y-1 text-xs sm:grid-cols-[auto_minmax(0,1fr)]">
            <Row label={t("permission_smart.coworker")} value={activeOption.context.coworker} />
            <Row label={t("permission_smart.applies_where")} value={whereText(activeOption)} />
            <Row label={t("permission_smart.duration")} value={t(`permission_smart.durations.${activeOption.duration}`)} />
            <Row label={t("permission_smart.revoke")} value={t("permission_smart.revoke_how")} />
          </dl>
          {needsEstimate ? (
            <p role="status" className="text-xs font-medium">
              {estimateError ? estimateError : estimate == null ? t("approval_inbox.estimating") : t("approval_inbox.estimate", { count: estimate })}
            </p>
          ) : null}
          <SummaryList items={activeOption.summary.allows} title={t("permission_smart.allows")} />
          <SummaryList items={activeOption.summary.excludes} title={t("permission_smart.excludes")} />
          {activeOption.prefix && request ? (
            <div className="space-y-1 pt-1" data-testid="smart-permission-prefix">
              <label className="block text-xs font-semibold text-text-primary" htmlFor={prefixId}>
                {t("permission_smart.prefix_label")}
              </label>
              <Input
                className="font-mono text-xs"
                disabled={busy || resolvingPrefix}
                id={prefixId}
                onChange={(event) => {
                  setPrefix(event.target.value)
                  setPrefixError(null)
                }}
                spellCheck={false}
                value={prefix ?? ""}
              />
              <p className="text-xs text-text-secondary">{t("permission_smart.prefix_hint", { command: activeOption.prefix.full })}</p>
              {prefixError ? (
                <p className="text-xs text-danger" role="alert">
                  {prefixError}
                </p>
              ) : null}
            </div>
          ) : null}
          {activeOption.context.operation ? (
            <details className="text-xs" data-testid="smart-permission-technical">
              <summary className="cursor-pointer font-medium text-text-secondary">{t("permission_decision.technical_details")}</summary>
              <dl className="mt-1 grid gap-x-3 gap-y-1 sm:grid-cols-[auto_minmax(0,1fr)]">
                <Row label={t("permission_smart.operation")} value={activeOption.context.operation} />
                {activeOption.breadth ? <Row label={t("permission_smart.breadth")} value={t(`permission_smart.breadths.${activeOption.breadth}`)} /> : null}
              </dl>
            </details>
          ) : null}
          <div className="flex flex-wrap items-center gap-2 pt-1">
            <button
              className={`${BUTTON} bg-brand text-on-brand`}
              disabled={busy || resolvingPrefix || (needsEstimate && estimate == null) || (!!activeOption.prefix && !prefix?.trim())}
              onClick={() => void confirm(activeOption)}
              type="button"
            >
              {busy || resolvingPrefix ? t("permission_smart.applying") : t("permission_smart.confirm")}
            </button>
            <button className="text-sm font-medium text-text-secondary underline-offset-2 hover:underline" disabled={busy} onClick={leavePreview} type="button">
              {t("permission_smart.back")}
            </button>
            {grantOnly ? null : request ? (
              <button
                className="text-sm font-medium text-brand underline-offset-2 hover:underline"
                disabled={busy}
                onClick={() => setCustomizing(true)}
                ref={customizeRef}
                type="button"
              >
                {t("permission_smart.customize")}
              </button>
            ) : (
              <Link className="text-sm font-medium text-brand underline-offset-2 hover:underline" to={customizeTo}>
                {t("permission_smart.customize")}
              </Link>
            )}
          </div>
        </section>
      ) : (
        <div
          className="sticky bottom-0 -mx-1 space-y-2 bg-surface-raised px-1 pb-[max(0.25rem,env(safe-area-inset-bottom))] pt-2"
          data-testid="smart-permission-footer"
        >
          <div aria-label={t("permission_smart.group")} className="flex flex-wrap items-center gap-2" role="group">
            {!grantOnly ? (
              <button className={`${BUTTON} bg-brand text-on-brand`} disabled={busy} onClick={onAllowOnce} type="button">
                {t("permission_smart.allow_once")}
              </button>
            ) : null}
            <button className={`${BUTTON} border border-border text-text-secondary`} disabled={busy} onClick={onDeny} type="button">
              {t("permission_smart.deny")}
            </button>
            {availableOptions.length ? (
              <Select
                aria-label={t("permission_smart.remember_control")}
                className="min-w-0 flex-[2_1_10rem] px-2 text-sm"
                disabled={busy}
                onChange={(event) => {
                  const next = availableOptions.find((candidate) => optionKey(candidate) === event.target.value)
                  if (!next) return
                  setSelectedOption(next)
                  setPreviewing(true)
                }}
                ref={scopeRef}
                value=""
              >
                <option value="">{t("permission_smart.remember_placeholder")}</option>
                {availableOptions.map((candidate) => (
                  <option key={optionKey(candidate)} value={optionKey(candidate)}>
                    {rememberLabel(candidate)}
                  </option>
                ))}
              </Select>
            ) : null}
          </div>
        </div>
      )}
      {request ? (
        <Modal className={EDITOR_PANEL} label={t("permission_editor.title")} onClose={() => setCustomizing(false)} open={customizing}>
          <PermissionRuleEditor
            onApplied={({ policy, additionalResolved }) => {
              if (additionalResolved != null) onResolved?.(additionalResolved)
              setCustomizing(false)
              // The saved rule is standing policy; this pending call still needs its own decision.
              onCustomized?.(policy === "deny" ? "denied" : "approved")
            }}
            onCancel={() => {
              setCustomizing(false)
              requestAnimationFrame(() => customizeRef.current?.focus())
            }}
            seed={{
              kind: "request",
              requestId: request.requestId,
              itemId: request.itemId,
              duration: activeOption?.duration,
              breadth: activeOption?.breadth,
              prefix: activeOption?.prefix ? prefix?.trim() || activeOption.prefix.value : undefined
            }}
          />
        </Modal>
      ) : null}
      <p aria-live="polite" className="sr-only" role="status">
        {previewing && activeOption ? t("permission_smart.status_preview", { action: label }) : ""}
      </p>
      {failure ? (
        <p className="text-xs text-danger" role="alert">
          {failure}
        </p>
      ) : null}
    </div>
  )

  function whereText(candidate: SmartPermissionOption) {
    const lifetime = candidate.draft.chat_session_id
      ? t("approval_inbox.chat_scope", { id: candidate.draft.chat_session_id })
      : candidate.draft.job_id
        ? t("approval_inbox.job_scope", { id: candidate.draft.job_id })
        : null
    return [lifetime, candidate.context.repository, candidate.context.resource_scope_label || t("permission_smart.any_scope")].filter(Boolean).join(" · ")
  }
}

function Row({ label, value }: { label: string; value: string | null }) {
  if (!value) return null
  return (
    <>
      <dt className="font-medium text-text-muted">{label}</dt>
      <dd className="break-words text-text-secondary">{value}</dd>
    </>
  )
}

function SummaryList({ title, items }: { title: string; items: string[] }) {
  if (!items.length) return null
  return (
    <div>
      <p className="font-medium text-text-muted">{title}</p>
      <ul className="list-disc space-y-0.5 pl-4 text-text-secondary">
        {items.map((item) => (
          <li className="break-words" key={item}>
            {item}
          </li>
        ))}
      </ul>
    </div>
  )
}

/** Link from a decided item to the auditable, revocable rule it created. */
export function LinkedPermissionRule({ authority }: { authority?: { kind: string; id: number } | null }) {
  const { t } = useT("settings")
  if (authority?.kind !== "PermissionRule") return null
  return (
    <Link className="text-xs font-medium text-brand hover:underline" to={`${SMART_CUSTOMIZE_PATH}?rule=${authority.id}`}>
      {t("permission_smart.linked_rule", { id: authority.id })}
    </Link>
  )
}
