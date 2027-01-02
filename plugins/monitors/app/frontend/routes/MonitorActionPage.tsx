import { useState, type ComponentType } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useLocation, useNavigate } from "react-router-dom"
import { useActionPublisher } from "@app/pluginSdk"
import { reportHandledError } from "@app/lib/handledErrorReporting"
import { postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { base, CheckScope, preview, reviewRequest, type CheckAction, type Preview } from "../api/checkActions"
import { fetchEditorState, fetchModules, fetchTargets, fetchTemplates, startDryRun, type DisableBody, type SaveOutcome } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DisableForm } from "../components/DisableForm"
import { DryRunPanel } from "../components/DryRunPanel"
import { RefusalList } from "../components/RefusalList"
import { VersionsPanel } from "../components/VersionsPanel"
import { MonitorEditorPage } from "./MonitorEditorPage"
import { ModuleForm } from "./MonitorModulesPage"
import { TargetForm } from "./MonitorTargetsPage"
import { TemplateForm } from "./MonitorTemplatesPage"

type Props = { action: CheckAction; record: Preview; done: () => void }

function TargetEditor({ action, record, done }: Props) {
  const { t } = useT("monitors")
  const query = useQuery({ queryKey: ["monitors", "targets"], queryFn: fetchTargets })
  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("targets_error_loading")}</Notice>
  const { targets, credentials, repositories } = query.data
  const target = action.key === "new_target" ? null : targets.find((row) => row.id === record.target_id)
  if (target === undefined) return <Notice tone="danger">{t("actions.stale")}</Notice>
  return <TargetForm credentials={credentials} repositories={repositories} target={target} onDone={done} />
}

function ModuleEditor({ record, done }: Props) {
  const { t } = useT("monitors")
  const query = useQuery({ queryKey: ["monitors", "modules"], queryFn: fetchModules })
  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("modules_error_loading")}</Notice>
  const shared = query.data.modules.find((row) => String(row.id) === record.child)
  if (!shared) return <Notice tone="danger">{t("actions.stale")}</Notice>
  return <ModuleForm module={shared} onDone={done} />
}

function TemplateEditor({ record, done }: Props) {
  const { t } = useT("monitors")
  const query = useQuery({ queryKey: ["monitors", "templates"], queryFn: fetchTemplates })
  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("templates_error_loading")}</Notice>
  const template = query.data.templates.find((row) => row.id === record.template_id)
  if (!template) return <Notice tone="danger">{t("actions.stale")}</Notice>
  return <TemplateForm template={template} onDone={done} />
}

function Disable({ action, record, done }: Props) {
  const { t } = useT("monitors")
  const step = action.key === "disable_step"
  const path = base + "/" + record.monitor_id + (step ? "/steps/" + record.child : "") + "/disable"
  const save = useMutation({
    mutationFn: (body: DisableBody) => postJson<SaveOutcome>(path, { ...body, monitor_action: action }),
    onSuccess: (result) => {
      if (!result.held_for_approval) done()
    }
  })
  if (save.data?.held_for_approval) return <Notice tone="warning">{t("held_body")}</Notice>
  return (
    <DisableForm
      label={t("actions." + action.key)}
      noExpiryHint={t(step ? "disable_step_no_expiry_hint" : "disable_monitor_no_expiry_hint")}
      pending={save.isPending}
      error={save.error}
      onCancel={done}
      onSubmit={(body) => save.mutate(body)}
    />
  )
}

function EnableStep({ action, record, done }: Props) {
  const { t } = useT("monitors")
  const dry = useMutation({
    mutationFn: async () => {
      const state = await fetchEditorState(record.monitor_id)
      const definition = structuredClone(state.definition)
      const step = definition && [...definition.steps, ...definition.teardown].find((item) => item.id === record.child)
      if (!definition || !step || state.monitor.action_target?.revision !== record.parent.revision || state.monitor.target_id !== record.target_id)
        throw new Error(t("actions.stale"))
      Object.assign(step, { enabled: true, disabled_reason: null, disabled_until: null })
      return startDryRun({ target_id: record.target_id, definition, monitor_action: { ...action, key: "dry_run", target: record.parent } })
    }
  })
  const save = useMutation({
    mutationFn: () => postJson(base + "/" + record.monitor_id + "/steps/" + record.child + "/enable", { monitor_action: action }),
    onSuccess: done
  })
  return (
    <>
      <Notice>{t("editor_dry_run_required")}</Notice>
      <Button disabled={dry.isPending || save.isPending} onClick={() => dry.mutate()}>
        {t("editor_dry_run")}
      </Button>
      {dry.data && <DryRunPanel runId={dry.data.run.id} />}
      <Button variant="primary" disabled={dry.isPending || save.isPending} onClick={() => save.mutate()}>
        {t("enable_step")}
      </Button>
      {(dry.error || save.error) && <RefusalList error={dry.error || save.error} fallback={t("enable_step_error")} />}
    </>
  )
}

function AlertForm({ action, record, done }: Props) {
  const { t } = useT("monitors")
  const [reason, setReason] = useState("")
  const acknowledge = action.key === "acknowledge"
  const client = useQueryClient()
  const save = useMutation({
    mutationFn: () =>
      postJson(base + "/" + record.monitor_id + "/failures/" + record.child + (acknowledge ? "/acknowledge" : "/investigate"), {
        monitor_action: action,
        reason
      }),
    onSuccess: async () => {
      await Promise.all([client.invalidateQueries({ queryKey: MONITORS_QUERY_KEY }), acknowledge && client.invalidateQueries({ queryKey: ["bootstrap"] })])
      done()
    }
  })
  return (
    <form
      className="space-y-4"
      onSubmit={(event) => {
        event.preventDefault()
        save.mutate()
      }}
    >
      {acknowledge ? (
        <label className="block space-y-1">
          {t("failure_acknowledge_reason")}
          <Input required value={reason} onChange={(event) => setReason(event.target.value)} />
        </label>
      ) : (
        <Notice>{t("actions.investigate_hint")}</Notice>
      )}
      <Button variant="primary" type="submit" disabled={save.isPending || (acknowledge && !reason.trim())}>
        {t("actions." + action.key)}
      </Button>
      {save.error && <RefusalList error={save.error} fallback={t("actions.stale")} />}
    </form>
  )
}

// This endpoint is token-only. Keep the token in the password field, out of
// query keys, action inputs, URLs, persisted state and mutation variables.
function Deployment({ action, record }: Props) {
  const { t } = useT("monitors")
  const [pending, setPending] = useState(false)
  const [result, setResult] = useState<string>()
  const [error, setError] = useState(false)
  if (result) return <Notice tone="success">{result}</Notice>
  return (
    <form
      className="space-y-4"
      onSubmit={async (event) => {
        event.preventDefault()
        const form = event.currentTarget
        const fields = new FormData(form)
        form.reset()
        setPending(true)
        setError(false)
        try {
          const response = await fetch("/api/v1/admin/monitors/targets/" + record.target_id + "/deploys", {
            method: "POST",
            credentials: "omit",
            redirect: "error",
            headers: { "Content-Type": "application/json", Authorization: "Bearer " + fields.get("token") },
            body: JSON.stringify({ revision: fields.get("revision"), monitor_action: action })
          })
          if (!response.ok) {
            setError(true)
            return
          }
          const data = await response.json()
          setResult(t(data.recorded ? "actions.recorded" : "actions.unchanged"))
        } catch {
          reportHandledError(new Error("Deployment response unavailable"), {
            surface: "monitors",
            operation: "announce_deploy",
            stage: "fetch",
            recoverability: "retryable"
          })
          setError(true)
        } finally {
          setPending(false)
        }
      }}
    >
      <Notice tone="warning">{t("actions.deploy_hint")}</Notice>
      <label className="block">
        {t("actions.revision")}
        <Input name="revision" required />
      </label>
      <label className="block">
        {t("actions.token")}
        <Input type="password" autoComplete="off" name="token" required />
      </label>
      <Button variant="primary" disabled={pending} type="submit">
        {t("actions.announce")}
      </Button>
      {error && (
        <Notice tone="danger" role="alert">
          {t("actions.deploy_error")}
        </Notice>
      )}
    </form>
  )
}

const forms: Record<string, ComponentType<Props>> = {
  disable_monitor: Disable,
  disable_step: Disable,
  enable_step: EnableStep,
  deploy: Deployment,
  new_module: ({ done }) => <ModuleForm module={null} onDone={done} />,
  edit_module: ModuleEditor,
  new_target: TargetEditor,
  edit_target: TargetEditor,
  new_template: ({ done }) => <TemplateForm template={null} onDone={done} />,
  edit_template: TemplateEditor,
  acknowledge: AlertForm,
  investigate: AlertForm,
  compare_versions: ({ record }) => <VersionsPanel compareOnly monitorId={record.monitor_id} />
}

export function MonitorActionPage() {
  const { t } = useT("monitors")
  const location = useLocation()
  const navigate = useNavigate()
  const action = reviewRequest(new URLSearchParams(location.search))
  const query = useQuery({ queryKey: ["monitor_action", action], queryFn: ({ signal }) => preview(action, signal), retry: false, gcTime: 0 })
  const record = query.data
  useActionPublisher({ current: record?.parent, focus: action.target?.type === "monitor_alert" ? action.target : undefined })
  const done = () => navigate(withRoutePrefix(record ? "/monitors/" + record.monitor_id : "/monitors", routePrefix(location.pathname)), { replace: true })
  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError || !record)
    return (
      <Notice role="alert" tone="danger">
        {t("actions.stale")}
      </Notice>
    )
  if (action.key === "edit_monitor" || action.key === "dry_run")
    return (
      <CheckScope.Provider value={action}>
        <MonitorEditorPage monitorId={record.monitor_id} />
      </CheckScope.Provider>
    )
  const Form = Object.hasOwn(forms, action.key) && forms[action.key]
  if (!Form) return <Notice tone="danger">{t("actions.stale")}</Notice>
  return (
    <Page.Root size="wide" gutter="responsive">
      <Page.Header>
        <PageHeading>{t("actions." + action.key)}</PageHeading>
        <Page.Description>{record.label}</Page.Description>
      </Page.Header>
      <div className="max-w-2xl space-y-4 rounded-[var(--radius-panel)] border border-border bg-surface p-4">
        <CheckScope.Provider value={action}>
          <Form action={action} record={record} done={done} />
        </CheckScope.Provider>
        <Button variant="secondary" onClick={done}>
          {t("back_to_monitor")}
        </Button>
      </div>
    </Page.Root>
  )
}
