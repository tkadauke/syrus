import { useEffect, useState } from "react"
import { useLocation, useNavigate, useSearchParams } from "react-router-dom"
import { useQuery } from "@tanstack/react-query"
import { getJson } from "@app/api/client"
import { useActionContext } from "@app/actions/ActionScope"
import { Button } from "@app/components/Button"
import { Skeleton } from "@app/components/Card"
import { Modal } from "@app/components/Modal"
import { useT } from "@app/hooks/useT"
import { allowed, inventory, registerHost, type Workflow, type Key } from "./actionWorkflow"
import { Attach, Download, Publish, RelatedReports } from "./ActionForms"
import { Decisions } from "./Decisions"
import { Filing } from "./Filing"
import { ChatPanel, Picker, Review as MessageReview } from "./GroupChat"
import type { Detail } from "./IncidentView"
import { Participants } from "./Participants"
import { ResponsePanel } from "./ResponsePanel"
import { Review } from "./Review"
import { Work } from "./Work"
import NotificationOptions from "./ui_slots/NotificationOptions"

function Form({ request, close }: { request: Workflow; close: () => void }) {
  const { t } = useT("incidents")
  const { key, current, focus } = request
  const { data, isError } = useQuery<{ incident?: Detail }>({
    queryKey: ["incident-action", request],
    gcTime: 0,
    retry: false,
    queryFn: async ({ signal }) => {
      if (!(await allowed(request, signal))) throw new Error(t("unavailable"))
      if (!current) return {}
      const result = await getJson<{ incident: Detail }>("/api/v1/app/incidents/" + encodeURIComponent(current.id) + "?source=1", { signal })
      if (result.incident?.display_id !== current.id || result.incident.action_revision !== current.revision) throw new Error(t("unavailable"))
      return result
    }
  })
  const unavailable = <p role="alert">{t("unavailable")}</p>
  if (isError) return unavailable
  if (!data) return <Skeleton className="h-20" />
  if (key === "file") return <Filing close={close} />
  if (key === "related") return <RelatedReports />
  if (key === "message" && focus) {
    const [reference, message, file] = focus.id.split(":")
    return (
      <MessageReview
        path={"/api/v1/app/incidents/" + reference + "/chat"}
        selection={{ message_id: Number(message), attachment_id: file ? Number(file) : undefined }}
        expected={focus.revision}
        close={close}
      />
    )
  }
  const record = data.incident
  if (!record?.response) return unavailable
  const reference = record.display_id
  const path = "/api/v1/app/incidents/" + reference + "/chat"
  const props = { reference, close }
  const work = { ...props, planned: record.planned }
  const team = { reference, repositories: record.repositories }
  const response = { record, live: record.response, onMergeRequested: close, close }
  const forms = {
    link: () => <Work {...work} mode="link" />,
    unlink: () => (focus ? <Work {...work} mode="unlink" selected={focus.id} /> : unavailable),
    followUp: () => <Work {...work} mode="followUp" />,
    connect: () => <ChatPanel path={path} connectOnly={{ close, reference }} />,
    promote: () => <Picker path={path} close={close} />,
    upload: () => <Publish {...props} readers={response.live.readers} upload />,
    download: () => <Download reference={reference} />,
    post: () => <Publish {...props} readers={response.live.readers} upload={false} />,
    respond: () => <Participants {...team} replyOnly close={close} />,
    manage: () => <Participants {...team} close={close} />,
    attach: () => <Attach {...props} />,
    propose: () => <ResponsePanel {...response} mode="propose" />,
    reviewDecision: () => <Decisions reference={reference} pendingOnly />,
    draft: () => <Review {...props} startDraft />,
    request: () => <Review {...props} />,
    preferences: () => <NotificationOptions />,
    resolve: () => <ResponsePanel {...response} mode="resolve" />
  }
  if (!Object.hasOwn(forms, key)) return unavailable
  return (
    <div className="space-y-3">
      <p className="text-text-secondary">
        <span className="font-mono">{reference}</span> · {record.title}
      </p>
      {forms[key as keyof typeof forms]()}
    </div>
  )
}

export function ActionHost() {
  const store = useActionContext()
  const location = useLocation()
  const context = store?.snapshot()
  if (context && !context.plugins.includes("incidents")) return null
  return <Host key={JSON.stringify([location.key, context?.account, context?.plugins, context?.accessVersion])} />
}
function Host() {
  const { t } = useT("incidents")
  const navigate = useNavigate()
  const [params] = useSearchParams()
  const store = useActionContext()
  const [local, setLocal] = useState<Workflow>()
  useEffect(() => registerHost(setLocal), [])
  const key = params.get("incidentAction") as Key
  const id = params.get("reference")
  const revision = params.get("revision")
  const request =
    local ??
    (Object.hasOwn(inventory, key)
      ? { key, account: Number(params.get("account")), current: id && revision ? { type: "incident", id, revision } : undefined }
      : undefined)
  if (!request || (store && request.account !== store.snapshot().account)) return null
  const close = () => (local ? setLocal(undefined) : navigate("/incidents", { replace: true }))
  const label = t("commands." + request.key)
  return (
    <Modal
      open
      label={label}
      onClose={close}
      className="max-h-[90dvh] w-full max-w-2xl overflow-y-auto rounded-xl bg-surface p-5 text-sm shadow-lg [overflow-wrap:anywhere]"
    >
      <div className="mb-4 flex items-center justify-between gap-3 border-b border-border pb-3">
        <h2 className="text-lg font-medium">
          <span aria-hidden="true" className="mr-2 font-bold text-brand">
            &gt;
          </span>
          {label}
        </h2>
        <Button variant="secondary" onClick={close}>
          {t("close")}
        </Button>
      </div>
      <Form key={JSON.stringify(request)} request={request} close={close} />
    </Modal>
  )
}
