import { useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Form } from "@app/components/ui/Form"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import {
  createSharedModule,
  createTarget,
  fetchSharedModules,
  fetchTargets,
  refusalsOf,
  updateSharedModule,
  updateTarget,
  type CredentialChoice,
  type Refusal,
  type SharedModuleEntry,
  type TargetEntry,
  type TargetInput
} from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { RefusalList } from "../components/editor/RefusalList"

// Targets and shared modules: what monitors check and the script helpers they
// share. Reading is open; changing needs an operator and goes through the rule
// service, which refuses an unknown credential, a bad URL or a type error.
export function MonitorTargetsPage() {
  const { t } = useT("monitors")
  usePageTitle(t("targets_heading"))
  const prefix = routePrefix(useLocation().pathname)
  const targets = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "targets"], queryFn: fetchTargets })
  const modules = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "shared_modules"], queryFn: fetchSharedModules })

  return (
    <Page.Root aria-label={t("targets_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{t("targets_heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("targets_description")}</Page.Description>
      </Page.Header>
      {targets.isPending ? <Notice>{t("loading")}</Notice> : null}
      {targets.isError ? <Notice tone="danger">{t("targets_error_loading")}</Notice> : null}
      {targets.isSuccess ? (
        <div className="space-y-10">
          {!targets.data.can_change ? <Notice>{t("editor_read_only")}</Notice> : null}
          <TargetsSection canChange={targets.data.can_change} credentials={targets.data.credentials} targets={targets.data.targets} />
          {modules.isSuccess ? <ModulesSection canChange={modules.data.can_change} modules={modules.data.shared_modules} /> : null}
          {modules.isError ? <Notice tone="danger">{t("modules_error_loading")}</Notice> : null}
        </div>
      ) : null}
    </Page.Root>
  )
}

type TargetDraft = {
  id: number | null
  name: string
  baseUrl: string
  hostsText: string
  refs: Array<{ name: string; credential: string }>
  revisionOn: boolean
  revision: { method: string; path: string; json_path: string; credential: string }
}

function blankTarget(): TargetDraft {
  return {
    id: null,
    name: "",
    baseUrl: "",
    hostsText: "",
    refs: [],
    revisionOn: false,
    revision: { method: "GET", path: "/", json_path: "$.revision", credential: "" }
  }
}

function draftOf(target: TargetEntry): TargetDraft {
  return {
    id: target.id,
    name: target.name,
    baseUrl: target.base_url,
    hostsText: target.allowed_hosts.join("\n"),
    refs: target.credential_refs.map((ref) => ({ ...ref })),
    revisionOn: target.revision_source !== null,
    revision: {
      method: target.revision_source?.method ?? "GET",
      path: target.revision_source?.path ?? "/",
      json_path: target.revision_source?.json_path ?? "$.revision",
      credential: target.revision_source?.credential ?? ""
    }
  }
}

function inputOf(draft: TargetDraft): TargetInput {
  const revision = draft.revision
  return {
    name: draft.name,
    base_url: draft.baseUrl,
    allowed_hosts: draft.hostsText
      .split("\n")
      .map((host) => host.trim())
      .filter(Boolean),
    credential_refs: draft.refs,
    revision_source: draft.revisionOn
      ? { method: revision.method, path: revision.path, json_path: revision.json_path, ...(revision.credential ? { credential: revision.credential } : {}) }
      : null
  }
}

function TargetsSection({ targets, credentials, canChange }: { targets: TargetEntry[]; credentials: CredentialChoice[]; canChange: boolean }) {
  const { t } = useT("monitors")
  const [editing, setEditing] = useState<TargetDraft | null>(null)

  return (
    <section aria-label={t("targets_section")} className="space-y-3">
      <div className="flex items-center gap-3">
        <h2 className="text-base font-medium text-text-primary">{t("targets_section")}</h2>
        {canChange ? (
          <Button onClick={() => setEditing(blankTarget())} size="sm" variant="secondary">
            {t("targets_new")}
          </Button>
        ) : null}
      </div>
      {targets.length === 0 ? <p className="text-sm text-text-muted">{t("targets_empty")}</p> : null}
      <ul aria-label={t("targets_list_aria")} className="divide-y divide-border rounded-[var(--radius-panel)] border border-border bg-surface">
        {targets.map((target) => (
          <li className="space-y-1 px-4 py-3 text-sm" data-target-id={target.id} key={target.id}>
            <div className="flex flex-wrap items-center gap-3">
              <span className="font-medium text-text-primary">{target.name}</span>
              <span className="font-mono text-xs text-text-muted">{target.base_url}</span>
              <span className="text-xs text-text-muted">{t("targets_monitors_count", { count: target.monitors_count })}</span>
              {canChange ? (
                <Button className="ml-auto" onClick={() => setEditing(draftOf(target))} size="sm" variant="secondary">
                  {t("targets_edit")}
                </Button>
              ) : null}
            </div>
            <p className="text-xs text-text-muted">
              {t("targets_hosts")}: <span className="font-mono">{target.allowed_hosts.join(", ")}</span>
            </p>
            {target.credential_refs.length > 0 ? (
              <p className="text-xs text-text-muted">
                {t("targets_credentials")}:{" "}
                <span className="font-mono">{target.credential_refs.map((ref) => `${ref.name} → ${ref.credential}`).join(", ")}</span>
              </p>
            ) : null}
            {target.revision_source ? (
              <p className="text-xs text-text-muted">
                {t("targets_revision")}:{" "}
                <span className="font-mono">
                  {target.revision_source.method} {target.revision_source.path} {target.revision_source.json_path}
                </span>
              </p>
            ) : null}
          </li>
        ))}
      </ul>
      {editing ? <TargetForm credentials={credentials} draft={editing} key={editing.id ?? "new"} onClose={() => setEditing(null)} /> : null}
    </section>
  )
}

function TargetForm({ draft: initial, credentials, onClose }: { draft: TargetDraft; credentials: CredentialChoice[]; onClose: () => void }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [draft, setDraft] = useState(initial)
  const [refusals, setRefusals] = useState<Refusal[]>([])
  const mutation = useMutation({
    mutationFn: () => (draft.id === null ? createTarget(inputOf(draft)) : updateTarget(draft.id, inputOf(draft))),
    onMutate: () => setRefusals([]),
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: [...MONITORS_QUERY_KEY, "targets"] })
      onClose()
    },
    onError: (error) => setRefusals(refusalsOf(error))
  })
  const refNames = draft.refs.map((ref) => ref.name).filter(Boolean)
  const set = (patch: Partial<TargetDraft>) => setDraft((current) => ({ ...current, ...patch }))

  return (
    <form
      aria-label={draft.id === null ? t("targets_form_new") : t("targets_form_edit", { name: initial.name })}
      className="space-y-4 rounded-[var(--radius-panel)] border border-border bg-surface p-4"
      onSubmit={(event) => {
        event.preventDefault()
        mutation.mutate()
      }}
    >
      <h3 className="text-sm font-medium text-text-primary">{draft.id === null ? t("targets_form_new") : t("targets_form_edit", { name: initial.name })}</h3>
      <div className="grid gap-3 sm:grid-cols-2">
        <Form.Field controlId="target-name">
          <Form.Label>{t("targets_name")}</Form.Label>
          <Form.Input onChange={(event) => set({ name: event.target.value })} value={draft.name} />
        </Form.Field>
        <Form.Field controlId="target-base-url">
          <Form.Label>{t("targets_base_url")}</Form.Label>
          <Form.Input onChange={(event) => set({ baseUrl: event.target.value })} placeholder="https://staging.example.com" value={draft.baseUrl} />
        </Form.Field>
      </div>
      <Form.Field controlId="target-hosts">
        <Form.Label>{t("targets_allowed_hosts")}</Form.Label>
        <Form.Textarea className="font-mono text-xs" onChange={(event) => set({ hostsText: event.target.value })} rows={3} value={draft.hostsText} />
        <Form.HelpText>{t("targets_allowed_hosts_help")}</Form.HelpText>
      </Form.Field>

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-text-primary">{t("targets_credentials")}</legend>
        {draft.refs.map((ref, index) => (
          <div className="flex flex-wrap items-end gap-3" data-credential-ref={index} key={index}>
            <Form.Field className="w-40" controlId={`target-ref-${index}-name`}>
              <Form.Label>{t("targets_ref_name")}</Form.Label>
              <Form.Input
                className="font-mono"
                onChange={(event) => set({ refs: draft.refs.map((entry, position) => (position === index ? { ...entry, name: event.target.value } : entry)) })}
                value={ref.name}
              />
            </Form.Field>
            <Form.Field className="w-64" controlId={`target-ref-${index}-credential`}>
              <Form.Label>{t("targets_ref_credential")}</Form.Label>
              <Form.Select
                onChange={(event) =>
                  set({ refs: draft.refs.map((entry, position) => (position === index ? { ...entry, credential: event.target.value } : entry)) })
                }
                value={ref.credential}
              >
                <option value="">{t("targets_choose_credential")}</option>
                {ref.credential && !credentials.some((choice) => choice.name === ref.credential) ? (
                  <option value={ref.credential}>{ref.credential}</option>
                ) : null}
                {credentials.map((choice) => (
                  <option key={choice.name} value={choice.name}>
                    {choice.name}
                  </option>
                ))}
              </Form.Select>
            </Form.Field>
            <Button onClick={() => set({ refs: draft.refs.filter((_, position) => position !== index) })} size="sm" variant="secondary">
              {t("targets_remove_credential")}
            </Button>
          </div>
        ))}
        <Button onClick={() => set({ refs: [...draft.refs, { name: "", credential: "" }] })} size="sm" variant="secondary">
          {t("targets_add_credential")}
        </Button>
      </fieldset>

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-text-primary">{t("targets_revision")}</legend>
        <Form.Field controlId="target-revision-on">
          <Form.Checkbox checked={draft.revisionOn} label={t("targets_revision_on")} onChange={(event) => set({ revisionOn: event.target.checked })} />
        </Form.Field>
        {draft.revisionOn ? (
          <div className="flex flex-wrap items-end gap-3">
            <Form.Field className="w-28" controlId="target-revision-method">
              <Form.Label>{t("targets_revision_method")}</Form.Label>
              <Form.Select onChange={(event) => set({ revision: { ...draft.revision, method: event.target.value } })} value={draft.revision.method}>
                <option value="GET">GET</option>
                <option value="POST">POST</option>
              </Form.Select>
            </Form.Field>
            <Form.Field className="w-48" controlId="target-revision-path">
              <Form.Label>{t("targets_revision_path")}</Form.Label>
              <Form.Input
                className="font-mono"
                onChange={(event) => set({ revision: { ...draft.revision, path: event.target.value } })}
                value={draft.revision.path}
              />
            </Form.Field>
            <Form.Field className="w-48" controlId="target-revision-json-path">
              <Form.Label>{t("targets_revision_json_path")}</Form.Label>
              <Form.Input
                className="font-mono"
                onChange={(event) => set({ revision: { ...draft.revision, json_path: event.target.value } })}
                value={draft.revision.json_path}
              />
            </Form.Field>
            <Form.Field className="w-44" controlId="target-revision-credential">
              <Form.Label>{t("targets_revision_credential")}</Form.Label>
              <Form.Select onChange={(event) => set({ revision: { ...draft.revision, credential: event.target.value } })} value={draft.revision.credential}>
                <option value="">{t("targets_revision_no_credential")}</option>
                {refNames.map((name) => (
                  <option key={name} value={name}>
                    {name}
                  </option>
                ))}
              </Form.Select>
            </Form.Field>
          </div>
        ) : null}
      </fieldset>

      <RefusalList refusals={refusals} />
      <div className="flex gap-2">
        <Button disabled={mutation.isPending} type="submit">
          {mutation.isPending ? t("editor_saving") : t("targets_save")}
        </Button>
        <Button onClick={onClose} variant="secondary">
          {t("cancel")}
        </Button>
      </div>
    </form>
  )
}

function ModulesSection({ modules, canChange }: { modules: SharedModuleEntry[]; canChange: boolean }) {
  const { t } = useT("monitors")
  const [editing, setEditing] = useState<{ id: number | null; name: string; description: string; source: string } | null>(null)

  return (
    <section aria-label={t("modules_section")} className="space-y-3">
      <div className="flex items-center gap-3">
        <h2 className="text-base font-medium text-text-primary">{t("modules_section")}</h2>
        {canChange ? (
          <Button onClick={() => setEditing({ id: null, name: "", description: "", source: "" })} size="sm" variant="secondary">
            {t("modules_new")}
          </Button>
        ) : null}
      </div>
      <p className="text-sm text-text-muted">{t("modules_description")}</p>
      {modules.length === 0 ? <p className="text-sm text-text-muted">{t("modules_empty")}</p> : null}
      <ul aria-label={t("modules_list_aria")} className="divide-y divide-border rounded-[var(--radius-panel)] border border-border bg-surface">
        {modules.map((entry) => (
          <li className="flex flex-wrap items-center gap-3 px-4 py-2 text-sm" data-module-id={entry.id} key={entry.id}>
            <span className="font-mono text-text-primary">{entry.name}</span>
            <span className="text-xs text-text-muted">{t("version_label", { number: entry.version_number ?? 0 })}</span>
            {entry.description ? <span className="text-xs text-text-muted">{entry.description}</span> : null}
            {canChange ? (
              <Button
                className="ml-auto"
                onClick={() => setEditing({ id: entry.id, name: entry.name, description: entry.description ?? "", source: entry.source })}
                size="sm"
                variant="secondary"
              >
                {t("targets_edit")}
              </Button>
            ) : null}
          </li>
        ))}
      </ul>
      {editing ? <ModuleForm draft={editing} key={editing.id ?? "new"} onClose={() => setEditing(null)} /> : null}
    </section>
  )
}

function ModuleForm({ draft: initial, onClose }: { draft: { id: number | null; name: string; description: string; source: string }; onClose: () => void }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [draft, setDraft] = useState(initial)
  const [refusals, setRefusals] = useState<Refusal[]>([])
  const mutation = useMutation({
    mutationFn: () =>
      draft.id === null
        ? createSharedModule({ name: draft.name, description: draft.description || undefined, source: draft.source })
        : updateSharedModule(draft.id, draft.source),
    onMutate: () => setRefusals([]),
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: [...MONITORS_QUERY_KEY, "shared_modules"] })
      onClose()
    },
    onError: (error) => setRefusals(refusalsOf(error))
  })

  return (
    <form
      aria-label={draft.id === null ? t("modules_form_new") : t("modules_form_edit", { name: initial.name })}
      className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-4"
      onSubmit={(event) => {
        event.preventDefault()
        mutation.mutate()
      }}
    >
      <div className="grid gap-3 sm:grid-cols-2">
        <Form.Field controlId="module-name">
          <Form.Label>{t("modules_name")}</Form.Label>
          <Form.Input
            className="font-mono"
            disabled={draft.id !== null}
            onChange={(event) => setDraft({ ...draft, name: event.target.value })}
            value={draft.name}
          />
        </Form.Field>
        <Form.Field controlId="module-description">
          <Form.Label>{t("modules_description_label")}</Form.Label>
          <Form.Input disabled={draft.id !== null} onChange={(event) => setDraft({ ...draft, description: event.target.value })} value={draft.description} />
        </Form.Field>
      </div>
      <Form.Field controlId="module-source">
        <Form.Label>{t("editor_script_source")}</Form.Label>
        <Form.Textarea className="font-mono text-xs" onChange={(event) => setDraft({ ...draft, source: event.target.value })} rows={10} value={draft.source} />
        <Form.HelpText>{t("modules_source_help")}</Form.HelpText>
      </Form.Field>
      <RefusalList refusals={refusals} />
      <div className="flex gap-2">
        <Button disabled={mutation.isPending} type="submit">
          {mutation.isPending ? t("editor_saving") : t("modules_save")}
        </Button>
        <Button onClick={onClose} variant="secondary">
          {t("cancel")}
        </Button>
      </div>
    </form>
  )
}
