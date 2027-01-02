import { CheckScope } from "../api/checkActions"
import { useContext, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { Textarea } from "@app/components/Textarea"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { createTemplate, fetchTemplates, updateTemplate, type MonitorTemplate } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { RefusalList } from "../components/RefusalList"

export function MonitorTemplatesPage() {
  const { t } = useT("monitors")
  usePageTitle(t("templates_heading"))
  const prefix = routePrefix(useLocation().pathname)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "templates"], queryFn: fetchTemplates })
  const [editing, setEditing] = useState<MonitorTemplate | "new" | null>(null)
  return (
    <Page.Root gutter="responsive" size="wide">
      <Page.Header>
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/admin/monitors", prefix)}>
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{t("templates_heading")}</PageHeading>
        <Page.Description>{t("templates_description")}</Page.Description>
      </Page.Header>
      <Button onClick={() => setEditing("new")} variant="primary">
        {t("templates_new")}
      </Button>
      {editing ? (
        <TemplateForm key={editing === "new" ? "new" : editing.id} template={editing === "new" ? null : editing} onDone={() => setEditing(null)} />
      ) : null}
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("templates_error_loading")}</Notice> : null}
      {query.data ? (
        <ul className="divide-y divide-border rounded-[var(--radius-panel)] border border-border bg-surface">
          {query.data.templates.map((template) => (
            <li className="flex items-center gap-3 p-4 text-sm" key={template.id}>
              <span className="font-medium">{template.name}</span>
              <span className="text-text-muted">{t("version_number", { number: template.version_number })}</span>
              <span className="text-text-muted">{t("templates_monitor_count", { count: template.monitors_count })}</span>
              <Button className="ml-auto" onClick={() => setEditing(template)} size="sm" variant="secondary">
                {t("edit")}
              </Button>
            </li>
          ))}
        </ul>
      ) : null}
    </Page.Root>
  )
}

export function TemplateForm({ template: initialTemplate, onDone }: { template: MonitorTemplate | null; onDone: () => void }) {
  const action = useContext(CheckScope)
  // Keep the revision and member rows paired with the draft across refetches.
  const [template] = useState(initialTemplate)
  const monitor_action = action && { ...action, template_revision: template?.template_revision }
  const { t } = useT("monitors")
  const client = useQueryClient()
  const [name, setName] = useState(template?.name ?? "")
  const [variables, setVariables] = useState((template?.variable_names ?? []).join(", "))
  const [monitorVariables, setMonitorVariables] = useState<Record<string, Record<string, unknown>>>(() =>
    Object.fromEntries((template?.monitors ?? []).map((monitor) => [String(monitor.id), monitor.variables]))
  )
  const [definition, setDefinition] = useState(JSON.stringify(template?.definition ?? { steps: [], teardown: [] }, null, 2))
  const variableNames = variables
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean)
  const mutation = useMutation({
    mutationFn: () => {
      const body = { monitor_action, variable_names: variableNames, definition: JSON.parse(definition) }
      const rows = Object.fromEntries(
        Object.entries(monitorVariables).map(([id, values]) => [id, Object.fromEntries(variableNames.map((variable) => [variable, values[variable] ?? ""]))])
      )
      return template ? updateTemplate(template.id, { ...body, monitor_variables: rows }) : createTemplate({ name, ...body })
    },
    onSuccess: async () => {
      await client.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
      onDone()
    }
  })
  return (
    <form
      className={action ? "space-y-4" : "my-4 space-y-4 rounded-[var(--radius-panel)] border border-border bg-surface p-4"}
      onSubmit={(event) => {
        event.preventDefault()
        mutation.mutate()
      }}
    >
      {template ? (
        <div className="space-y-1">
          <h2 className="break-words text-base font-medium text-text-primary">
            {template.name}
            {template.version_number != null && <span className="text-sm text-text-muted"> · {t("version_label", { number: template.version_number })}</span>}
          </h2>
          {action && <p className="text-sm text-text-muted">{t("templates_description")}</p>}
        </div>
      ) : (
        <label className="block space-y-1 text-sm">
          <span>{t("editor_name")}</span>
          <Input value={name} onChange={(event) => setName(event.target.value)} />
        </label>
      )}
      <label className="block space-y-1 text-sm">
        <span>{t("templates_variables")}</span>
        <Input value={variables} onChange={(event) => setVariables(event.target.value)} />
      </label>
      {template?.monitors.length ? (
        <fieldset className="min-w-0 space-y-3">
          <legend className="text-sm font-medium">{t("templates_affected", { count: template.monitors.length })}</legend>
          {template.monitors.map((monitor) => (
            <div className="space-y-2 rounded border border-border p-3" key={monitor.id}>
              <div className="break-words text-sm font-medium">{monitor.name}</div>
              {variableNames.length > 0 && (
                <div className="grid gap-2 sm:grid-cols-2">
                  {variableNames.map((variable) => (
                    <label className="space-y-1 text-sm" key={variable}>
                      <span>{variable}</span>
                      <Input
                        aria-label={`${monitor.name}: ${variable}`}
                        value={String(monitorVariables[String(monitor.id)]?.[variable] ?? "")}
                        onChange={(event) =>
                          setMonitorVariables((current) => ({
                            ...current,
                            [String(monitor.id)]: { ...current[String(monitor.id)], [variable]: event.target.value }
                          }))
                        }
                      />
                    </label>
                  ))}
                </div>
              )}
            </div>
          ))}
        </fieldset>
      ) : null}
      <label className="block space-y-1 text-sm">
        <span>{t("templates_definition")}</span>
        <Textarea className="font-mono text-xs" rows={18} value={definition} onChange={(event) => setDefinition(event.target.value)} />
      </label>
      {mutation.isError ? <RefusalList error={mutation.error} fallback={t("templates_save_error")} /> : null}
      <div className="flex gap-2">
        <Button type="submit" variant="primary">
          {t("templates_save")}
        </Button>
        <Button type="button" variant="secondary" onClick={onDone}>
          {t("cancel")}
        </Button>
      </div>
    </form>
  )
}
