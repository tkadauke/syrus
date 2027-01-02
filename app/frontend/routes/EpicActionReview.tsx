import { Select } from "../components/Select"
import { useState } from "react"
import { createRoot } from "react-dom/client"
import { fetchEpicHistory, type EpicUnlandPlan, type EpicVersionRecord } from "../api/epics"
import { Button } from "../components/Button"
import { Input } from "../components/Input"
import { Modal } from "../components/Modal"
import { UnlandPlanConfirmation } from "../components/UnlandPlanConfirmation"
import { useT } from "../hooks/useT"

type Branch = { slug: string; current_base: string; target_base: string; repair_reasons: string[] }
type Stack = { branch_order: Branch[]; actions: Branch[]; skipped_nodes: { slug: string; reason: string }[] }
export type Preview = {
  slug: string
  title: string
  path: string
  repository_id: number
  states?: string[]
  dependencies?: { id: number; label: string }[]
  modes?: string[]
  mode?: string
  review?: string
  plan?: EpicUnlandPlan | Stack
}

type Fields = { value: string; review?: string }

export async function reviewEpic(command: string, data: Preview, id: number, signal: AbortSignal) {
  const history = command === "history" ? (await fetchEpicHistory(id, { signal })).versions : undefined
  signal.throwIfAborted()
  return new Promise<Fields | null>((resolve) => {
    // Modal owns the portal and keyboard focus. Retire it with the invocation,
    // including route, account and publisher changes while reviewing a plan.
    const root = createRoot(document.createElement("div"))
    const cancel = () => close(null)
    function close(fields: Fields | null) {
      signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve(fields)
    }
    signal.addEventListener("abort", cancel, { once: true })
    root.render(<EpicReview command={command} data={data} history={history} close={close} />)
  })
}

function EpicReview({
  command,
  data,
  history,
  close
}: {
  command: string
  data: Preview
  history?: EpicVersionRecord[]
  close: (fields: Fields | null) => void
}) {
  const { t } = useT("epics")
  const [value, setValue] = useState(data.mode ?? "")
  const [confirming, setConfirming] = useState(false)
  const title = t(`actions.${command}`)
  const options = data.dependencies?.map((item) => [String(item.id), item.label]) ?? (data.states ?? data.modes)?.map((item) => [item, t(`actions.${item}`)])
  const stack = data.plan && "branch_order" in data.plan ? data.plan : undefined
  const reversal = data.plan && "commits" in data.plan ? data.plan : undefined
  const readOnly = !!history || command === "plan" || stack?.actions.length === 0
  const needsReview = ["state", "remove_dependency", "restack", "approval", "reassign"].includes(command)
  const cancel = () => close(history || command === "plan" ? { value } : null)
  return (
    <Modal
      open
      label={title}
      onClose={cancel}
      className="max-h-[90dvh] w-full max-w-2xl overflow-auto rounded-xl bg-surface p-6 text-sm text-text-primary shadow-xl"
    >
      <form
        className="space-y-4"
        onSubmit={(event) => {
          event.preventDefault()
          if (readOnly) return cancel()
          if (needsReview && !confirming) return setConfirming(true)
          close({ value: value.trim(), review: data.review })
        }}
      >
        <h2 className="text-xl font-semibold">{title}</h2>
        <p className="break-words text-text-secondary">
          {data.slug} · {data.title}
        </p>
        {history && <CompareHistory versions={history} />}
        {stack && (
          <>
            <ol className="list-inside list-decimal space-y-2 break-all">
              {stack.branch_order.map((node) => (
                <li key={node.slug}>
                  {node.slug} · {node.current_base} → {node.target_base} {node.repair_reasons.length > 0 && t("actions.repair")}
                </li>
              ))}
            </ol>
            {stack.skipped_nodes.map((node) => (
              <p key={node.slug}>
                {t("actions.skipped")} · {node.slug} · {t(`actions.skip_reason.${node.reason}`)}
              </p>
            ))}
            {!stack.actions.length && <p>{t("actions.no_repairs")}</p>}
          </>
        )}
        {reversal && (
          <UnlandPlanConfirmation
            subject={command === "plan" ? reversal.subject : t("unland_confirm_subject", { subject: reversal.subject })}
            details={[
              t("unland_confirm_affected", { affected: reversal.affected.join(", ") }),
              t("unland_confirm_commits", { commits: reversal.commits.join(", ") }),
              t("unland_confirm_files", { files: reversal.files.join(", ") }),
              t("unland_confirm_dependents", { dependents: reversal.dependents.join(", ") || t("none") }),
              t("unland_confirm_deployment", {
                stages:
                  Object.entries(reversal.deployment_stages)
                    .map(([job, stages]) => job + " · " + stages.join(", "))
                    .join("; ") || t("none")
              }),
              t("unland_confirm_graders", { graders: reversal.graders.join(", ") || t("none") })
            ]}
            deploymentWarning={t("unland_confirm_deploy_warning")}
            warnings={reversal.warnings}
          />
        )}
        {!readOnly &&
          !reversal &&
          (confirming ? (
            <p className="break-words font-medium">{options?.find(([id]) => id === value)?.[1] ?? value}</p>
          ) : (
            <label className="block space-y-2">
              <span>{t(`actions.field_${command}`)}</span>
              {options ? (
                <Select required value={value} onChange={(event) => setValue(event.target.value)}>
                  <option value="">—</option>
                  {options.map(([id, label]) => (
                    <option key={id} value={id}>
                      {label}
                    </option>
                  ))}
                </Select>
              ) : (
                <Input required type={command === "reassign" ? "email" : "text"} value={value} onChange={(event) => setValue(event.target.value)} />
              )}
            </label>
          ))}
        <div className="flex flex-wrap justify-end gap-2">
          <Button type="button" variant="secondary" onClick={() => (confirming ? setConfirming(false) : cancel())}>
            {t(readOnly || confirming ? "actions.back" : "cancel")}
          </Button>
          {!readOnly && (
            <Button
              type="submit"
              variant={command === "unland" || confirming ? "danger" : "primary"}
              disabled={!reversal && (!value.trim() || value === data.mode)}
            >
              {needsReview && !confirming ? t("actions.review") : title}
            </Button>
          )}
        </div>
      </form>
    </Modal>
  )
}

function CompareHistory({ versions }: { versions: EpicVersionRecord[] }) {
  const { t } = useT("epics")
  const [index, setIndex] = useState(0)
  const version = versions[index]
  if (!version) return <p>{t("no_history")}</p>
  return (
    <>
      <Select aria-label={t("history")} value={index} onChange={(event) => setIndex(Number(event.target.value))}>
        {versions.map((item, i) => (
          <option key={item.id} value={i}>
            {new Date(item.created_at).toLocaleString()} · {item.actor.email_address} · #{item.id}
          </option>
        ))}
      </Select>
      <div className="grid gap-4 sm:grid-cols-2">
        {(["before", "after"] as const).map((side) => (
          <div key={side} className="min-w-0 space-y-2 whitespace-pre-wrap break-words">
            <h3 className="font-semibold">{t(`title_${side}`)}</h3>
            <p>{version[`title_${side}`] ?? t("empty_value")}</p>
            <h3 className="font-semibold">{t(`description_${side}`)}</h3>
            <p>{version[`description_${side}`] ?? t("empty_value")}</p>
          </div>
        ))}
      </div>
    </>
  )
}
