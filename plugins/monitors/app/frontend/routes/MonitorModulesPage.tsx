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
import { createModule, fetchModules, updateModule, type ModuleRecord } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { selectedRow } from "./selectedRow"
import { RefusalList } from "../components/RefusalList"

// Shared script modules: helpers several monitors attach. Each save is a new
// immutable version, type-checked before it is stored.
export function MonitorModulesPage({ selectedId }: { selectedId?: string }) {
  const { t } = useT("monitors")
  usePageTitle(t("modules_heading"))
  const prefix = routePrefix(useLocation().pathname)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "modules"], queryFn: fetchModules, staleTime: 30_000 })
  const [editing, setEditing] = useState<ModuleRecord | "new" | null>(null)

  return (
    <Page.Root aria-label={t("modules_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{t("modules_heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("modules_description")}</Page.Description>
      </Page.Header>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("modules_error_loading")}</Notice> : null}
      {query.isSuccess ? (
        <div className="space-y-6">
          <div>
            <Button onClick={() => setEditing("new")} variant="primary">
              {t("modules_new")}
            </Button>
          </div>
          {editing !== null ? (
            <ModuleForm key={editing === "new" ? "new" : editing.id} module={editing === "new" ? null : editing} onDone={() => setEditing(null)} />
          ) : null}
          {query.data.modules.length === 0 ? <p className="text-sm text-text-muted">{t("modules_empty")}</p> : null}
          <ul aria-label={t("modules_list_aria")} className="divide-y divide-border rounded-[var(--radius-panel)] border border-border bg-surface">
            {query.data.modules.map((shared) => (
              <li
                {...selectedRow(shared.id, selectedId)}
                className="aria-[current=location]:bg-brand/10 flex flex-wrap items-center gap-3 px-4 py-3 text-sm"
                data-module={shared.name}
                key={shared.id}
              >
                <span className="font-mono text-text-primary">{shared.name}</span>
                {shared.version_number != null ? (
                  <span className="text-xs text-text-muted">{t("version_number", { number: shared.version_number })}</span>
                ) : null}
                {shared.description ? <span className="text-xs text-text-muted">{shared.description}</span> : null}
                <Button
                  aria-label={t("module_edit_aria", { name: shared.name })}
                  className="ml-auto"
                  onClick={() => setEditing(shared)}
                  size="sm"
                  variant="secondary"
                >
                  {t("edit")}
                </Button>
              </li>
            ))}
          </ul>
        </div>
      ) : null}
    </Page.Root>
  )
}

export function ModuleForm({ module: shared, onDone }: { module: ModuleRecord | null; onDone: () => void }) {
  const monitor_action = useContext(CheckScope)
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [name, setName] = useState(shared?.name ?? "")
  const [description, setDescription] = useState(shared?.description ?? "")
  const [source, setSource] = useState(shared?.source ?? "")
  const mutation = useMutation({
    mutationFn: () => (shared ? updateModule(shared.id, { monitor_action, source }) : createModule({ monitor_action, name, description, source })),
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
      onDone()
    }
  })

  return (
    <form
      aria-label={shared ? t("module_form_edit", { name: shared.name }) : t("module_form_new")}
      className="space-y-4 rounded-[var(--radius-panel)] border border-border bg-surface p-4"
      onSubmit={(event) => {
        event.preventDefault()
        mutation.mutate()
      }}
    >
      {shared === null ? (
        <div className="grid gap-4 sm:grid-cols-2">
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("editor_name")}</span>
            <Input onChange={(event) => setName(event.target.value)} value={name} />
          </label>
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("module_description")}</span>
            <Input onChange={(event) => setDescription(event.target.value)} value={description} />
          </label>
        </div>
      ) : null}
      <label className="block space-y-1 text-sm">
        <span className="text-text-muted">{t("module_source")}</span>
        <Textarea className="font-mono text-xs" onChange={(event) => setSource(event.target.value)} rows={14} spellCheck={false} value={source} />
      </label>
      {mutation.isError ? <RefusalList error={mutation.error} fallback={t("module_save_error")} /> : null}
      <div className="flex gap-2">
        <Button disabled={mutation.isPending} type="submit" variant="primary">
          {t("module_save")}
        </Button>
        <Button onClick={onDone} type="button" variant="secondary">
          {t("cancel")}
        </Button>
      </div>
    </form>
  )
}
