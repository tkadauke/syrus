import { postJson } from "@app/api/client"
import type { ActionTarget } from "@app/pluginSdk"
import { useQuery } from "@tanstack/react-query"
import { useLocation, useNavigate, useParams } from "react-router-dom"
import { Modal } from "@app/components/Modal"
import { Button, Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"

function previewRuns(account: number, target: ActionTarget, signal: AbortSignal) {
  const command = target.type === "cron_template" ? "previewTemplate" : "preview"
  return postJson<{ name: string; timezone: string; runs: string[] }>("/api/v1/app/scheduled_tasks/actions", { account, command, target }, signal)
}

export function RunPreview() {
  const { t, i18n } = useT("scheduled_tasks")
  const location = useLocation()
  const navigate = useNavigate()
  const { id } = useParams()
  const params = new URLSearchParams(location.search)
  const account = Number(params.get("account"))
  const template = location.pathname.includes("/cron_templates/")
  const target = { type: template ? "cron_template" : "scheduled_task", id: id ?? "", revision: params.get("revision") ?? "" }
  const preview = useQuery({
    queryKey: ["scheduled_tasks", "preview", account, target],
    queryFn: ({ signal }) => previewRuns(account, target, signal),
    retry: false
  })
  const close = () => navigate(location.pathname, { replace: true })
  const label = t(template ? "actions.previewTemplate" : "actions.preview")
  const data = preview.data
  return (
    <Modal open label={label} onClose={close}>
      <h2 className="mb-3 font-semibold">{label}</h2>
      {preview.isError ? (
        <Notice tone="danger">{t("actions.stale")}</Notice>
      ) : !data ? (
        <Notice>{t("actions.loading")}</Notice>
      ) : (
        <>
          <p className="[overflow-wrap:anywhere]">
            {data.name} · {data.timezone}
          </p>
          {data.runs.length ? (
            <ol className="my-3 space-y-1 text-sm">
              {data.runs.map((run) => (
                <li key={run}>
                  <time dateTime={run}>{new Date(run).toLocaleString(i18n.language, { timeZone: data.timezone, timeZoneName: "short" })}</time>
                </li>
              ))}
            </ol>
          ) : (
            <p>{t("actions.empty")}</p>
          )}
        </>
      )}
      <Button className="mt-4" onClick={close}>
        {t("actions.close")}
      </Button>
    </Modal>
  )
}
