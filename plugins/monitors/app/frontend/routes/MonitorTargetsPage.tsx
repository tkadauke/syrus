import { CheckScope } from "../api/checkActions"
import { useContext, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { createTarget, fetchTargets, updateTarget, type CredentialOption, type RepositoryOption, type TargetInput, type TargetRecord } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { selectedRow } from "./selectedRow"
import { RefusalList } from "../components/RefusalList"

type RefDraft = { name: string; credential: string }
type TargetDraft = {
  name: string
  baseUrl: string
  hostsText: string
  refs: RefDraft[]
  revisionEnabled: boolean
  revisionMethod: string
  revisionPath: string
  revisionJsonPath: string
  revisionCredential: string
  repositoryId: string
}

const EMPTY: TargetDraft = {
  name: "",
  baseUrl: "",
  hostsText: "",
  refs: [],
  revisionEnabled: false,
  revisionMethod: "GET",
  revisionPath: "/",
  revisionJsonPath: "$.revision",
  revisionCredential: "",
  repositoryId: ""
}

function draftOf(target: TargetRecord): TargetDraft {
  const source = target.revision_source
  return {
    name: target.name,
    baseUrl: target.base_url,
    hostsText: target.allowed_hosts.join("\n"),
    refs: target.credential_refs.map((ref) => ({ name: ref.name, credential: ref.credential })),
    revisionEnabled: source != null,
    revisionMethod: source?.method ?? "GET",
    revisionPath: source?.path ?? "/",
    revisionJsonPath: source?.json_path ?? "$.revision",
    revisionCredential: source?.credential ?? "",
    repositoryId: target.repository_id == null ? "" : String(target.repository_id)
  }
}

function inputOf(draft: TargetDraft): TargetInput {
  return {
    name: draft.name,
    base_url: draft.baseUrl,
    allowed_hosts: draft.hostsText
      .split("\n")
      .map((host) => host.trim())
      .filter(Boolean),
    credential_refs: draft.refs,
    repository_id: draft.repositoryId === "" ? null : Number(draft.repositoryId),
    revision_source: draft.revisionEnabled
      ? {
          method: draft.revisionMethod,
          path: draft.revisionPath,
          json_path: draft.revisionJsonPath,
          ...(draft.revisionCredential ? { credential: draft.revisionCredential } : {})
        }
      : null
  }
}

export function MonitorTargetsPage({ selectedId }: { selectedId?: string }) {
  const { t } = useT("monitors")
  usePageTitle(t("targets_heading"))
  const prefix = routePrefix(useLocation().pathname)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "targets"], queryFn: fetchTargets, staleTime: 30_000 })
  // null: no form; a target: editing it; "new": creating one.
  const [editing, setEditing] = useState<TargetRecord | "new" | null>(null)

  return (
    <Page.Root aria-label={t("targets_aria")} gutter="responsive" size="wide">
      <Page.Header>
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{t("targets_heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("targets_description")}</Page.Description>
      </Page.Header>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("targets_error_loading")}</Notice> : null}
      {query.isSuccess ? (
        <div className="space-y-6">
          <div>
            <Button onClick={() => setEditing("new")} variant="primary">
              {t("targets_new")}
            </Button>
          </div>
          {editing !== null ? (
            <TargetForm
              credentials={query.data.credentials}
              repositories={query.data.repositories}
              key={editing === "new" ? "new" : editing.id}
              onDone={() => setEditing(null)}
              target={editing === "new" ? null : editing}
            />
          ) : null}
          {query.data.targets.length === 0 ? <p className="text-sm text-text-muted">{t("targets_empty")}</p> : null}
          <ul aria-label={t("targets_list_aria")} className="divide-y divide-border rounded-[var(--radius-panel)] border border-border bg-surface">
            {query.data.targets.map((target) => (
              <li
                {...selectedRow(target.id, selectedId)}
                className="aria-[current=location]:bg-brand/10 flex flex-wrap items-start gap-3 px-4 py-3 text-sm"
                data-target-id={target.id}
                key={target.id}
              >
                <div className="min-w-0 flex-1 space-y-1">
                  <div className="font-medium text-text-primary">{target.name}</div>
                  <div className="font-mono text-xs text-text-muted">{target.base_url}</div>
                  <div className="text-xs text-text-muted">{t("target_hosts", { hosts: target.allowed_hosts.join(", ") })}</div>
                  <div className="text-xs text-text-muted">
                    {t("target_credentials", { credentials: target.credential_refs.map((ref) => `${ref.name} → ${ref.credential}`).join(", ") || "—" })}
                  </div>
                  <div className="text-xs text-text-muted">
                    {target.repository ? t("target_repository_linked", { repository: target.repository.slug }) : t("target_no_repository")}
                  </div>
                  <div className="text-xs text-text-muted">
                    {target.revision_source
                      ? t("target_revision", {
                          request: `${target.revision_source.method ?? "GET"} ${target.revision_source.path ?? ""} ${target.revision_source.json_path ?? ""}`
                        })
                      : t("target_no_revision")}
                  </div>
                </div>
                <span className="text-xs text-text-muted">{t("target_monitors", { count: target.monitors_count })}</span>
                <Button aria-label={t("target_edit_aria", { name: target.name })} onClick={() => setEditing(target)} size="sm" variant="secondary">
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

export function TargetForm({
  credentials,
  onDone,
  repositories,
  target
}: {
  credentials: CredentialOption[]
  onDone: () => void
  repositories: RepositoryOption[]
  target: TargetRecord | null
}) {
  const monitor_action = useContext(CheckScope)
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [draft, setDraft] = useState<TargetDraft>(target ? draftOf(target) : EMPTY)
  const patch = (changes: Partial<TargetDraft>) => setDraft((previous) => ({ ...previous, ...changes }))
  const mutation = useMutation({
    mutationFn: () => (target ? updateTarget(target.id, { ...inputOf(draft), monitor_action }) : createTarget({ ...inputOf(draft), monitor_action })),
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
      onDone()
    }
  })
  const credentialNames = credentials.map((credential) => credential.name)

  return (
    <form
      aria-label={target ? t("target_form_edit", { name: target.name }) : t("target_form_new")}
      className="space-y-4 rounded-[var(--radius-panel)] border border-border bg-surface p-4"
      onSubmit={(event) => {
        event.preventDefault()
        mutation.mutate()
      }}
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <label className="space-y-1 text-sm">
          <span className="text-text-muted">{t("editor_name")}</span>
          <Input onChange={(event) => patch({ name: event.target.value })} value={draft.name} />
        </label>
        <label className="space-y-1 text-sm">
          <span className="text-text-muted">{t("target_base_url")}</span>
          <Input onChange={(event) => patch({ baseUrl: event.target.value })} placeholder="https://staging.example.com" value={draft.baseUrl} />
        </label>
      </div>
      <div className="space-y-1 text-sm">
        <label className="block space-y-1">
          <span className="text-text-muted">{t("target_allow_list")}</span>
          <Textarea
            className="font-mono text-xs"
            onChange={(event) => patch({ hostsText: event.target.value })}
            rows={3}
            spellCheck={false}
            value={draft.hostsText}
          />
        </label>
        <p className="text-xs text-text-muted">{t("target_allow_list_hint")}</p>
      </div>

      <div className="space-y-1 text-sm">
        <label className="block space-y-1">
          <span className="text-text-muted">{t("target_repository")}</span>
          <Select onChange={(event) => patch({ repositoryId: event.target.value })} value={draft.repositoryId}>
            <option value="">—</option>
            {repositories.map((repository) => (
              <option key={repository.id} value={String(repository.id)}>
                {repository.slug}
              </option>
            ))}
          </Select>
        </label>
        <p className="text-xs text-text-muted">{t("target_repository_hint")}</p>
      </div>

      <fieldset className="space-y-2">
        <legend className="text-sm text-text-muted">{t("target_credential_refs")}</legend>
        {draft.refs.map((ref, index) => (
          <div className="flex flex-wrap items-center gap-2" key={index}>
            <Input
              aria-label={t("target_ref_name_aria", { number: index + 1 })}
              fullWidth={false}
              onChange={(event) =>
                patch({ refs: draft.refs.map((candidate, position) => (position === index ? { ...candidate, name: event.target.value } : candidate)) })
              }
              placeholder="api"
              value={ref.name}
            />
            <Select
              aria-label={t("target_ref_credential_aria", { number: index + 1 })}
              fullWidth={false}
              onChange={(event) =>
                patch({ refs: draft.refs.map((candidate, position) => (position === index ? { ...candidate, credential: event.target.value } : candidate)) })
              }
              value={ref.credential}
            >
              <option value="">{t("target_choose_credential")}</option>
              {[...new Set([...credentialNames, ref.credential].filter(Boolean))].map((name) => (
                <option key={name} value={name}>
                  {name}
                </option>
              ))}
            </Select>
            <Button
              aria-label={t("target_ref_remove_aria", { number: index + 1 })}
              onClick={() => patch({ refs: draft.refs.filter((_, position) => position !== index) })}
              size="sm"
              type="button"
              variant="secondary"
            >
              {t("editor_remove")}
            </Button>
          </div>
        ))}
        <Button onClick={() => patch({ refs: [...draft.refs, { name: "", credential: "" }] })} size="sm" type="button" variant="secondary">
          {t("target_add_credential")}
        </Button>
      </fieldset>

      <fieldset className="space-y-2">
        <legend className="text-sm text-text-muted">{t("target_revision_source")}</legend>
        <div className="text-sm">
          <Checkbox
            checked={draft.revisionEnabled}
            label={t("target_revision_enabled")}
            onChange={(event) => patch({ revisionEnabled: event.target.checked })}
          />
        </div>
        {draft.revisionEnabled ? (
          <div className="grid gap-3 sm:grid-cols-4">
            <label className="space-y-1 text-sm">
              <span className="text-text-muted">{t("target_revision_method")}</span>
              <Select onChange={(event) => patch({ revisionMethod: event.target.value })} value={draft.revisionMethod}>
                <option value="GET">GET</option>
                <option value="POST">POST</option>
              </Select>
            </label>
            <label className="space-y-1 text-sm">
              <span className="text-text-muted">{t("target_revision_path")}</span>
              <Input onChange={(event) => patch({ revisionPath: event.target.value })} value={draft.revisionPath} />
            </label>
            <label className="space-y-1 text-sm">
              <span className="text-text-muted">{t("target_revision_json_path")}</span>
              <Input onChange={(event) => patch({ revisionJsonPath: event.target.value })} value={draft.revisionJsonPath} />
            </label>
            <label className="space-y-1 text-sm">
              <span className="text-text-muted">{t("target_revision_credential")}</span>
              <Select onChange={(event) => patch({ revisionCredential: event.target.value })} value={draft.revisionCredential}>
                <option value="">—</option>
                {draft.refs
                  .filter((ref) => ref.name)
                  .map((ref) => (
                    <option key={ref.name} value={ref.name}>
                      {ref.name}
                    </option>
                  ))}
              </Select>
            </label>
          </div>
        ) : null}
      </fieldset>

      {mutation.isError ? <RefusalList error={mutation.error} fallback={t("target_save_error")} /> : null}
      <div className="flex gap-2">
        <Button disabled={mutation.isPending} type="submit" variant="primary">
          {t("target_save")}
        </Button>
        <Button onClick={onDone} type="button" variant="secondary">
          {t("cancel")}
        </Button>
      </div>
    </form>
  )
}
