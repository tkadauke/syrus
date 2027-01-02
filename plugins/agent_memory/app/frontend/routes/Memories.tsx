import { useActionPublisher } from "@app/pluginSdk"
import { useInfiniteQuery, useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { SectionHeading } from "@app/components/Heading"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import type { FormEvent } from "react"
import { useEffect, useState } from "react"
import { useLocation, useNavigate } from "react-router-dom"
import { ApiError } from "@app/api/client"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import {
  createMemory,
  deleteMemory,
  fetchMemories,
  fetchMemoriesMetadata,
  fetchMemoryAuditEvents,
  publishMemory,
  previewMemoryBackup,
  importMemoryBackup,
  unpublishMemory,
  updateMemory,
  type MemoriesPayload,
  type MemoriesMetadata,
  type MemoryAuditEvent,
  type MemoryAuditEventActor,
  type MemoryKind,
  type MemoryRow,
  type MemoryScope
} from "../api/memories"
import { CloseIcon } from "@app/components/CloseIcon"
import { FilterBar } from "@app/components/FilterBar"
import { Input } from "@app/components/Input"
import { NoticeToast } from "@app/components/NoticeToast"
import { Select } from "@app/components/Select"
import { UnderlineTabs } from "@app/components/Tabs"
import { Markdown } from "@app/lib/Markdown"
import { useConfirm } from "@app/hooks/useConfirm"
import { Button, buttonClasses } from "@app/components/Button"
import { PILL_TONE_CLASSES, TonePill } from "@app/components/StatusPill"
import { AdminEventLogTable, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import { Form, Notice, Page, PageHeading, Section, Text } from "@app/components/ui"

const kindKeys: Record<string, string> = {
  user_pref: "kind_user_pref",
  project_fact: "kind_project_fact",
  feedback: "kind_feedback",
  reference: "kind_reference",
  decision: "kind_decision"
}

const kindClasses: Record<string, string> = {
  user_pref: PILL_TONE_CLASSES.blue,
  project_fact: "bg-emerald-50 text-emerald-700 ring-emerald-200 dark:bg-emerald-950 dark:text-emerald-200 dark:ring-emerald-800",
  feedback: "bg-amber-50 text-amber-800 ring-amber-200 dark:bg-amber-950 dark:text-amber-200 dark:ring-amber-800",
  reference: "bg-slate-100 text-slate-700 ring-slate-200 dark:bg-slate-800 dark:text-slate-200 dark:ring-slate-700",
  decision: "bg-fuchsia-50 text-fuchsia-700 ring-fuchsia-200 dark:bg-fuchsia-950 dark:text-fuchsia-200 dark:ring-fuchsia-800"
}

function invalidateMemoryPages(queryClient: ReturnType<typeof useQueryClient>) {
  return queryClient.invalidateQueries({ predicate: (query) => query.queryKey[0] === "memories" && query.queryKey[1] !== "metadata" })
}

export function MemoriesRoute() {
  const { t } = useT("agent_memory")
  usePageTitle(t("heading"))
  const location = useLocation()
  const activeTab = new URLSearchParams(location.search).get("tab") === "backup" ? "backup" : "memories"
  const search = searchWithoutTab(location.search)
  const [notice, setNotice] = useState<string | null>(null)
  const memories = useQuery({
    enabled: activeTab === "memories",
    queryKey: ["memories", search],
    queryFn: () => fetchMemories(search)
  })
  const metadata = useQuery({ queryKey: ["memories", "metadata"], queryFn: fetchMemoriesMetadata, staleTime: Infinity })
  const tabItems = [
    { key: "memories", label: t("tab_memories"), to: tabPath(location.pathname, location.search, "memories") },
    { key: "backup", label: t("tab_backup_restore"), to: tabPath(location.pathname, location.search, "backup") }
  ]

  return (
    <Page.Root aria-label={t("aria_memories")} gutter="responsive" size="wide">
      <Page.Header>
        <PageHeading>{t("heading")}</PageHeading>
        <Page.Description className="max-w-2xl">{t("description")}</Page.Description>
      </Page.Header>

      <Page.Nav>
        <UnderlineTabs activeKey={activeTab} ariaLabel={t("tabs_aria")} items={tabItems} />
      </Page.Nav>

      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {metadata.isPending || (activeTab === "memories" && memories.isPending) ? <Notice>{t("loading")}</Notice> : null}
      {activeTab === "memories" && memories.isError ? <MemoriesError error={memories.error} /> : null}
      {metadata.isError ? <MemoriesError error={metadata.error} /> : null}
      {activeTab === "backup" && metadata.isSuccess ? <MemoryBackupControls metadata={metadata.data} onNotice={setNotice} /> : null}
      {activeTab === "memories" && memories.isSuccess && metadata.isSuccess ? (
        <MemoriesView
          onNotice={setNotice}
          payload={{
            ...memories.data,
            kinds: metadata.data.kinds,
            scopes: metadata.data.scopes,
            repositories: metadata.data.repositories,
            provider: metadata.data.provider,
            controls: metadata.data.controls
          }}
        />
      ) : null}
    </Page.Root>
  )
}

function searchWithoutTab(search: string) {
  const params = new URLSearchParams(search)
  params.delete("tab")
  const query = params.toString()
  return query ? `?${query}` : ""
}

function tabPath(pathname: string, search: string, tab: "memories" | "backup") {
  const params = new URLSearchParams(search)
  if (tab === "backup") params.set("tab", "backup")
  else params.delete("tab")
  const query = params.toString()
  return query ? `${pathname}?${query}` : pathname
}

function MemoryBackupControls({ metadata, onNotice }: { metadata: MemoriesMetadata; onNotice: (message: string) => void }) {
  const { t } = useT("agent_memory")
  const queryClient = useQueryClient()
  const [file, setFile] = useState<File | null>(null)
  const [policy, setPolicy] = useState("skip")
  const [preview, setPreview] = useState<Awaited<ReturnType<typeof previewMemoryBackup>> | null>(null)
  const supportsExport = metadata.provider?.capabilities.includes("backup_export")
  const supportsImport = metadata.provider?.capabilities.includes("backup_import")
  const previewMutation = useMutation({
    mutationFn: () => previewMemoryBackup(file!, policy),
    onSuccess: setPreview
  })
  const importMutation = useMutation({
    mutationFn: () => importMemoryBackup(preview!.preview_token!),
    onSuccess: async (result) => {
      setPreview(result)
      await invalidateMemoryPages(queryClient)
      onNotice(t("backup_imported"))
    }
  })

  return (
    <Section.Root>
      <SectionHeading>{t("backup_heading")}</SectionHeading>
      <Text>{t("backup_provider", { provider: metadata.provider?.name || t("backup_no_provider") })}</Text>
      <div className="mt-4 flex flex-wrap items-end gap-3">
        {supportsExport ? (
          <a className={buttonClasses("secondary")} href="/api/v1/app/memories/backup">
            {t("backup_download")}
          </a>
        ) : (
          <Button disabled title={t("backup_export_unsupported", { provider: metadata.provider?.name })}>
            {t("backup_download")}
          </Button>
        )}
        <label className="text-sm text-text-secondary">
          {t("backup_file")}
          <Input
            className="mt-1 block"
            disabled={!supportsImport}
            fullWidth={false}
            onChange={(event) => {
              setFile(event.target.files?.[0] || null)
              setPreview(null)
            }}
            id="backup-file"
            type="file"
            accept=".jsonl,application/x-ndjson"
          />
        </label>
        <label className="text-sm text-text-secondary">
          {t("backup_conflict_policy")}
          <Select
            className="mt-1 block"
            disabled={!supportsImport}
            value={policy}
            onChange={(event) => {
              setPolicy(event.target.value)
              setPreview(null)
            }}
          >
            <option value="skip">{t("backup_policy_skip")}</option>
            <option value="overwrite">{t("backup_policy_overwrite")}</option>
            <option value="fail">{t("backup_policy_fail")}</option>
          </Select>
        </label>
        <Button disabled={!supportsImport || !file || previewMutation.isPending} onClick={() => previewMutation.mutate()} variant="secondary">
          {t("backup_preview")}
        </Button>
      </div>
      {!supportsImport ? (
        <Text className="mt-2">{t("backup_import_unsupported", { provider: metadata.provider?.name || t("backup_no_provider") })}</Text>
      ) : null}
      {previewMutation.error ? <Notice tone="danger">{String(previewMutation.error)}</Notice> : null}
      {preview ? (
        <div className="mt-4 space-y-2">
          <Text>{t("backup_preview_counts", preview.counts)}</Text>
          {preview.transformations.length ? <Text>{t("backup_transformations", { count: preview.transformations.length })}</Text> : null}
          {preview.failures.map((failure, index) => (
            <Notice key={index} tone="danger">
              {failure.error}
            </Notice>
          ))}
          {preview.preview_token ? (
            <Button disabled={importMutation.isPending || preview.failures.length > 0} onClick={() => importMutation.mutate()} variant="primary">
              {t("backup_confirm_import")}
            </Button>
          ) : null}
        </div>
      ) : null}
    </Section.Root>
  )
}

function MemoriesView({ payload, onNotice }: { payload: MemoriesPayload; onNotice: (message: string | null) => void }) {
  const { t } = useT("agent_memory")
  const location = useLocation()
  const navigate = useNavigate()
  const params = new URLSearchParams(location.search)
  const compose = params.get("compose")
  const [creating, setCreating] = useState(compose === "new")
  const editing = payload.memories.find(
    (row) =>
      String(row.id) === compose && row.updated_at === params.get("revision") && row.permissions.can_manage && editableScope(row.scope) && !row.deleted_at
  )
  function closeComposer() {
    setCreating(false)
    if (compose) navigate(location.pathname, { replace: true })
  }
  const showDeleted = payload.deleted

  function toggleDeletedView() {
    const params = new URLSearchParams(location.search)
    if (showDeleted) params.delete("deleted")
    else params.set("deleted", "true")
    params.delete("page")
    navigate({ pathname: location.pathname, search: params.toString() ? `?${params.toString()}` : "" })
  }

  return (
    <>
      <Section.Root>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <FilterBar
            filter={payload.filter}
            filterSchema={payload.controls.filter_schema}
            legacyFilterKeys={["scope", "kind", "published", "search", "repository_id"]}
            pathname={location.pathname}
            search={location.search}
            suggestionSearch={{ surface: "memories", subject: "memory" }}
          />
          <div className="flex shrink-0 gap-2">
            <Button onClick={toggleDeletedView} variant="secondary">
              {showDeleted ? t("view_active") : t("view_deleted")}
            </Button>
            {showDeleted ? null : (
              <Button onClick={() => setCreating(true)} variant="primary">
                {t("create")}
              </Button>
            )}
          </div>
        </div>
      </Section.Root>
      <MemoriesTable onNotice={onNotice} payload={payload} showDeleted={showDeleted} />
      <MemoryPagination pagination={payload.pagination} />
      {compose && compose !== "new" && !editing ? <Notice tone="danger">{t("commands.stale")}</Notice> : null}
      {editing ? (
        <MemoryModal
          key={editing.id}
          editingRevision={editing.updated_at}
          memory={editing}
          mode="edit"
          onClose={closeComposer}
          onNotice={onNotice}
          payload={payload}
        />
      ) : null}
      {creating ? <MemoryModal mode="create" onClose={closeComposer} onNotice={onNotice} payload={payload} /> : null}
    </>
  )
}

function MemoriesTable({ payload, onNotice, showDeleted }: { payload: MemoriesPayload; onNotice: (message: string | null) => void; showDeleted: boolean }) {
  const { t } = useT("agent_memory")
  const showOwner = payload.current_user.admin
  const columns = memoryColumns({ onNotice, payload, showDeleted, showOwner, t })

  if (payload.memories.length === 0) {
    return (
      <Section.Root>
        <p className="text-sm text-text-muted">{showDeleted ? t("no_deleted_results") : t("no_results")}</p>
      </Section.Root>
    )
  }

  return (
    <Section.Root className="p-0">
      <AdminEventLogTable
        columns={columns}
        defaultSort={{ column: "created", direction: "desc" }}
        getRowKey={(memory) => memory.id}
        localSort
        panel={{ summary: t("heading"), meta: t("table_count", { count: payload.memories.length }) }}
        rows={payload.memories}
        storageKey={showDeleted ? "syrus.agent_memory.deleted.columns" : "syrus.agent_memory.active.columns"}
      />
    </Section.Root>
  )
}

function memoryColumns({
  onNotice,
  payload,
  showDeleted,
  showOwner,
  t
}: {
  onNotice: (message: string | null) => void
  payload: MemoriesPayload
  showDeleted: boolean
  showOwner: boolean
  t: (key: string, options?: Record<string, unknown>) => string
}): Array<AdminEventLogTableColumn<MemoryRow>> {
  const columns: Array<AdminEventLogTableColumn<MemoryRow>> = [
    {
      key: "kind",
      header: t("col_kind"),
      sort: "kind",
      sortValue: (memory) => t(memoryKindKey(memory.kind)),
      render: (memory) => <KindBadge kind={memory.kind} />
    },
    {
      key: "scope",
      header: t("col_scope"),
      sort: "scope",
      sortValue: (memory) => scopeLabel(memory, t),
      render: (memory) => <span className="text-text-secondary">{scopeLabel(memory, t)}</span>
    },
    {
      key: "content",
      header: t("col_content"),
      className: "max-w-2xl",
      sort: "content",
      sortValue: (memory) => memory.content,
      render: (memory) => <MemoryContentCell memory={memory} />
    },
    {
      key: showDeleted ? "deleted" : "published",
      header: showDeleted ? t("col_deleted") : t("col_published"),
      sort: showDeleted ? "deleted" : "published",
      sortValue: (memory) => (showDeleted ? memory.deleted_at : memory.published ? 1 : 0),
      render: (memory) => <MemoryStateCell memory={memory} showDeleted={showDeleted} />
    },
    {
      key: "created",
      header: t("col_created"),
      sort: "created",
      sortValue: (memory) => memory.created_at,
      render: (memory) => <RelativeTimestamp value={memory.created_at} />
    },
    {
      key: "actions",
      header: <span className="sr-only">{t("col_actions")}</span>,
      label: t("col_actions"),
      align: "right",
      pin: "end",
      required: true,
      render: (memory) => <MemoryActions memory={memory} onNotice={onNotice} payload={payload} showDeleted={showDeleted} />
    }
  ]

  if (showOwner) {
    columns.splice(2, 0, {
      key: "owner",
      header: t("col_owner"),
      sort: "owner",
      sortValue: (memory) => memory.owner.name,
      render: (memory) => <span className="text-text-secondary">{memory.owner.name}</span>
    })
  }

  return columns
}

function editableScope(scope: MemoryRow["scope"]): scope is MemoryScope {
  return scope === "global" || scope === "repository"
}

function scopeLabel(memory: MemoryRow, t: (key: string, options?: Record<string, unknown>) => string) {
  if (!editableScope(memory.scope)) return t("scope_" + memory.scope)
  return memory.scope === "global" ? t("scope_global") : memory.repository_name || `${t("scope_repository")} #${memory.scope_id}`
}

function memoryKindKey(kind: MemoryKind) {
  return kindKeys[kind] || kind
}

function MemoryContentCell({ memory }: { memory: MemoryRow }) {
  const { t } = useT("agent_memory")
  const [viewing, setViewing] = useState(false)
  useActionPublisher(viewing ? { current: { type: "memory", id: String(memory.id), revision: memory.updated_at } } : {})
  const [viewingHistory, setViewingHistory] = useState(false)

  return (
    <div className="text-text-primary">
      <Markdown className="chat-prose line-clamp-2 text-sm text-text-primary break-words" text={memory.content} />
      <div className="mt-1 flex flex-wrap items-center gap-2">
        <button className="text-xs text-brand-emphasis underline hover:no-underline" onClick={() => setViewing(true)} type="button">
          {t("see_more")}
        </button>
        {memory.changed && memory.permissions.can_manage ? (
          <button className="contents" onClick={() => setViewingHistory(true)} type="button">
            <TonePill tone="amber">{t("changed_badge")}</TonePill>
          </button>
        ) : null}
      </div>
      {viewing ? <MemoryContentModal memory={memory} onClose={() => setViewing(false)} /> : null}
      {viewingHistory ? <MemoryHistoryModal memory={memory} onClose={() => setViewingHistory(false)} /> : null}
    </div>
  )
}

function MemoryStateCell({ memory, showDeleted }: { memory: MemoryRow; showDeleted: boolean }) {
  const { t } = useT("agent_memory")

  if (!showDeleted) {
    return <TonePill tone={memory.published ? "green" : "gray"}>{memory.published ? t("published_label") : t("unpublished_label")}</TonePill>
  }

  return (
    <Text as="span">
      {memory.deleted_by ? t("deleted_by", { name: memory.deleted_by.name }) : t("deleted_by_unknown")}
      {memory.deleted_at ? (
        <>
          <br />
          <RelativeTimestamp value={memory.deleted_at} />
        </>
      ) : null}
    </Text>
  )
}

function MemoryActions({
  memory,
  payload,
  showDeleted,
  onNotice
}: {
  memory: MemoryRow
  payload: MemoriesPayload
  showDeleted: boolean
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("agent_memory")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const [editing, setEditing] = useState(false)
  const [viewingHistory, setViewingHistory] = useState(false)
  const publish = useMutation({
    mutationFn: () => (memory.published ? unpublishMemory(memory.id) : publishMemory(memory.id)),
    onSuccess: (payload) => {
      invalidateMemoryPages(queryClient)
      onNotice(payload.message || (memory.published ? t("unpublished_notice") : t("published_notice")))
    }
  })
  const destroy = useMutation({
    mutationFn: () => deleteMemory(memory.id),
    onSuccess: (payload) => {
      invalidateMemoryPages(queryClient)
      onNotice(payload.message || t("deleted"))
    }
  })

  return (
    <>
      <div className="flex justify-end gap-2">
        {memory.permissions.can_manage ? (
          <Button onClick={() => setViewingHistory(true)} size="sm" variant="secondary">
            {t("history")}
          </Button>
        ) : null}
        {!showDeleted && memory.permissions.can_manage && editableScope(memory.scope) ? (
          <Button onClick={() => setEditing(true)} size="sm" variant="secondary">
            {t("edit")}
          </Button>
        ) : null}
        {!showDeleted && memory.permissions.can_publish ? (
          <Button disabled={publish.isPending} onClick={() => publish.mutate()} size="sm" variant="secondary">
            {memory.published ? t("unpublish") : t("publish")}
          </Button>
        ) : null}
        {!showDeleted && memory.permissions.can_manage ? (
          <Button
            variant="danger"
            size="sm"
            disabled={destroy.isPending}
            onClick={async () => {
              if (await confirm({ message: t("confirm_delete"), destructive: true })) {
                onNotice(null)
                destroy.mutate()
              }
            }}
          >
            {destroy.isPending ? t("deleting") : t("delete")}
          </Button>
        ) : null}
      </div>
      {publish.isError ? (
        <Text as="p" className="mt-2 font-medium" role="alert" variant="caption" tone="danger">
          {errorMessage(publish.error, "Unable to change publish state.")}
        </Text>
      ) : null}
      {destroy.isError ? (
        <Text as="p" className="mt-2 font-medium" role="alert" variant="caption" tone="danger">
          {errorMessage(destroy.error, "Unable to delete memory.")}
        </Text>
      ) : null}
      {editing ? <MemoryModal memory={memory} mode="edit" onClose={() => setEditing(false)} onNotice={onNotice} payload={payload} /> : null}
      {viewingHistory ? <MemoryHistoryModal memory={memory} onClose={() => setViewingHistory(false)} /> : null}
      {dialog}
    </>
  )
}

function MemoryContentModal({ memory, onClose }: { memory: MemoryRow; onClose: () => void }) {
  const { t } = useT("agent_memory")
  useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") onClose()
    }
    document.addEventListener("keydown", onKeyDown)
    return () => document.removeEventListener("keydown", onKeyDown)
  }, [onClose])

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4" onClick={onClose}>
      <section
        aria-labelledby={`memory-content-modal-title-${memory.id}`}
        aria-modal="true"
        className="max-h-[calc(100vh-2rem)] w-full max-w-2xl overflow-y-auto rounded-lg bg-white shadow-xl dark:bg-gray-900"
        role="dialog"
        onClick={(event) => event.stopPropagation()}
      >
        <div className="space-y-4 p-5 sm:p-6">
          <div className="flex items-start justify-between gap-4">
            <SectionHeading id={`memory-content-modal-title-${memory.id}`}>{t("modal_content")}</SectionHeading>
            <button
              aria-label={t("common:close")}
              className="flex h-10 w-10 shrink-0 items-center justify-center rounded-lg text-gray-500 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-300"
              onClick={onClose}
              type="button"
            >
              <CloseIcon className="h-7 w-7" />
            </button>
          </div>
          <Markdown className="chat-prose text-sm text-gray-800 break-words dark:text-gray-200" text={memory.content} />
        </div>
      </section>
    </div>
  )
}

function MemoryHistoryModal({ memory, onClose }: { memory: MemoryRow; onClose: () => void }) {
  const { t } = useT("agent_memory")
  const query = useInfiniteQuery({
    queryKey: ["memory-audit-events", memory.id],
    queryFn: ({ pageParam }) => fetchMemoryAuditEvents(memory.id, pageParam),
    initialPageParam: undefined as number | undefined,
    getNextPageParam: (lastPage) => lastPage.next_cursor || undefined
  })

  useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") onClose()
    }
    document.addEventListener("keydown", onKeyDown)
    return () => document.removeEventListener("keydown", onKeyDown)
  }, [onClose])

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4" onClick={onClose}>
      <section
        aria-labelledby={`memory-history-modal-title-${memory.id}`}
        aria-modal="true"
        className="max-h-[calc(100vh-2rem)] w-full max-w-2xl overflow-y-auto rounded-lg bg-white shadow-xl dark:bg-gray-900"
        role="dialog"
        onClick={(event) => event.stopPropagation()}
      >
        <div className="space-y-4 p-5 sm:p-6">
          <div className="flex items-start justify-between gap-4">
            <SectionHeading id={`memory-history-modal-title-${memory.id}`}>{t("history_title")}</SectionHeading>
            <button
              aria-label={t("common:close")}
              className="flex h-10 w-10 shrink-0 items-center justify-center rounded-lg text-gray-500 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-300"
              onClick={onClose}
              type="button"
            >
              <CloseIcon className="h-7 w-7" />
            </button>
          </div>
          {query.isPending ? <Notice>{t("history_loading")}</Notice> : null}
          {query.isError ? (
            <Notice tone="danger" role="alert">
              {errorMessage(query.error, "Unable to load memory history.")}
            </Notice>
          ) : null}
          {query.isSuccess ? (
            <ol className="space-y-3">
              {query.data.pages
                .flatMap((page) => page.audit_events)
                .map((event) => (
                  <AuditEventRow key={event.id} event={event} />
                ))}
            </ol>
          ) : null}
          {query.hasNextPage ? (
            <Button disabled={query.isFetchingNextPage} onClick={() => query.fetchNextPage()} variant="secondary">
              {query.isFetchingNextPage ? t("history_loading") : t("history_load_more")}
            </Button>
          ) : null}
        </div>
      </section>
    </div>
  )
}

function AuditEventRow({ event }: { event: MemoryAuditEvent }) {
  const { t } = useT("agent_memory")

  return (
    <li className="rounded border border-border p-3">
      <div className="flex flex-wrap items-center justify-between gap-2 text-xs text-text-muted">
        <span className="font-medium text-text-secondary">{eventTypeLabel(event.event_type, t)}</span>
        <span>{actorLabel(event.actor, t)}</span>
        <RelativeTimestamp value={event.created_at} />
      </div>
      {event.event_type === "updated" ? (
        <div className="mt-2 grid gap-3 sm:grid-cols-2">
          <AuditEventSnapshot label={t("history_previous")} snapshot={event.previous} />
          <AuditEventSnapshot label={t("history_new")} snapshot={event.new} />
        </div>
      ) : (
        <div className="mt-2">
          <AuditEventSnapshot label={null} snapshot={event.event_type === "created" ? event.new : event.previous} />
        </div>
      )}
    </li>
  )
}

function AuditEventSnapshot({
  label,
  snapshot
}: {
  label: string | null
  snapshot: { content: string | null; kind: MemoryKind | null; confidence: number | null }
}) {
  const { t } = useT("agent_memory")

  return (
    <div>
      {label ? (
        <Text className="font-medium uppercase" variant="caption" tone="muted">
          {label}
        </Text>
      ) : null}
      <Text className="mt-1 whitespace-pre-wrap" tone="muted">
        {snapshot.content}
      </Text>
      <Text className="mt-1" variant="caption" tone="muted">
        {snapshot.kind ? kindLabel(snapshot.kind, t) : null}
        {snapshot.confidence != null ? ` · ${t("history_confidence", { value: snapshot.confidence })}` : null}
      </Text>
    </div>
  )
}

function eventTypeLabel(eventType: MemoryAuditEvent["event_type"], t: (key: string) => string) {
  if (eventType === "created") return t("history_event_created")
  if (eventType === "updated") return t("history_event_updated")
  return t("history_event_deleted")
}

function actorLabel(actor: MemoryAuditEventActor, t: (key: string, options?: Record<string, unknown>) => string) {
  if (actor.kind === "user") return t("history_actor_user", { name: actor.name || "—" })
  if (actor.kind === "agent") return t("history_actor_agent")
  return t("history_actor_system")
}

function MemoryModal({
  editingRevision,
  memory,
  mode,
  payload,
  onClose,
  onNotice
}: {
  memory?: MemoryRow
  editingRevision?: string
  mode: "create" | "edit"
  payload: MemoriesPayload
  onClose: () => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("agent_memory")
  const queryClient = useQueryClient()
  const [kind, setKind] = useState<MemoryKind>(memory?.kind || payload.kinds[0] || "user_pref")
  const [scope, setScope] = useState<MemoryScope>(memory && editableScope(memory.scope) ? memory.scope : "global")
  const [scopeId, setScopeId] = useState(memory?.scope_id ? String(memory.scope_id) : "")
  const [content, setContent] = useState(memory?.content || "")
  const title = mode === "create" ? t("title_create") : t("title_edit")
  const create = useMutation({
    mutationFn: () =>
      createMemory({
        kind,
        scope,
        scope_id: scope === "repository" ? Number(scopeId) : null,
        content
      }),
    onSuccess: (nextPayload) => {
      invalidateMemoryPages(queryClient)
      onNotice(nextPayload.message || t("created"))
      onClose()
    }
  })
  const update = useMutation({
    mutationFn: () =>
      updateMemory(
        memory?.id || 0,
        {
          content,
          kind,
          scope,
          scope_id: scope === "repository" ? Number(scopeId) : null
        },
        editingRevision ? { action_account: payload.current_user.id, action_revision: editingRevision } : undefined
      ),
    onSuccess: (nextPayload) => {
      invalidateMemoryPages(queryClient)
      onNotice(nextPayload.message || t("updated"))
      onClose()
    }
  })
  const pending = create.isPending || update.isPending
  const error = create.error || update.error

  useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") onClose()
    }
    document.addEventListener("keydown", onKeyDown)
    return () => document.removeEventListener("keydown", onKeyDown)
  }, [onClose])

  useEffect(() => {
    if (scope === "repository" && !scopeId && payload.repositories.length > 0) {
      setScopeId(String(payload.repositories[0].id))
    }
  }, [payload.repositories, scope, scopeId])

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    onNotice(null)
    if (mode === "create") create.mutate()
    else update.mutate()
  }

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4" onClick={onClose}>
      <section
        aria-labelledby="memory-modal-title"
        aria-modal="true"
        className="max-h-[calc(100vh-2rem)] w-full max-w-xl overflow-y-auto rounded-lg bg-white shadow-xl dark:bg-gray-900"
        role="dialog"
        onClick={(event) => event.stopPropagation()}
      >
        <form className="space-y-5 p-5 sm:p-6" onSubmit={submit}>
          <div className="flex items-start justify-between gap-4">
            <SectionHeading id="memory-modal-title">{title}</SectionHeading>
            <button
              aria-label={t("common:close")}
              className="flex h-10 w-10 shrink-0 items-center justify-center rounded-lg text-gray-500 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-300"
              onClick={onClose}
              type="button"
            >
              <CloseIcon className="h-7 w-7" />
            </button>
          </div>

          <div className="grid gap-4 sm:grid-cols-2">
            <Form.Field>
              <Form.Label htmlFor="memory-kind">{t("modal_kind")}</Form.Label>
              <Select className="mt-1" id="memory-kind" onChange={(event) => setKind(event.target.value as MemoryKind)} value={kind}>
                {payload.kinds.map((option) => (
                  <option key={option} value={option}>
                    {kindLabel(option, t)}
                  </option>
                ))}
              </Select>
            </Form.Field>
            <Form.Field>
              <Form.Label htmlFor="memory-scope">{t("modal_scope")}</Form.Label>
              <Select className="mt-1" id="memory-scope" onChange={(event) => setScope(event.target.value as MemoryScope)} value={scope}>
                {payload.scopes.filter(editableScope).map((option) => (
                  <option key={option} value={option}>
                    {option === "global" ? t("scope_global") : t("scope_repository")}
                  </option>
                ))}
              </Select>
            </Form.Field>
          </div>

          {scope === "repository" ? (
            <Form.Field>
              <Form.Label htmlFor="memory-repository">{t("modal_repository")}</Form.Label>
              <Select
                className="mt-1"
                disabled={payload.repositories.length === 0}
                id="memory-repository"
                onChange={(event) => setScopeId(event.target.value)}
                required
                value={scopeId}
              >
                {payload.repositories.length === 0 ? <option value="">{t("no_repositories")}</option> : null}
                {payload.repositories.map((repository) => (
                  <option key={repository.id} value={repository.id}>
                    {repository.name}
                  </option>
                ))}
              </Select>
            </Form.Field>
          ) : null}

          <Form.Field>
            <Form.Label htmlFor="memory-content">{t("modal_content_label")}</Form.Label>
            <textarea
              id="memory-content"
              className="mt-1 block min-h-40 w-full rounded border border-border bg-surface px-2 py-1.5 text-sm text-text-primary disabled:bg-surface-raised disabled:text-text-muted"
              maxLength={2000}
              onChange={(event) => setContent(event.target.value)}
              required
              value={content}
            />
          </Form.Field>

          {error ? (
            <Text as="p" className="font-medium" role="alert" variant="caption" tone="danger">
              {errorMessage(error, mode === "create" ? "Unable to create memory." : "Unable to update memory.")}
            </Text>
          ) : null}

          <Form.Actions>
            <Button onClick={onClose} variant="secondary">
              {t("cancel")}
            </Button>
            <Button disabled={pending} type="submit" variant="primary">
              {pending ? t("saving") : t("save")}
            </Button>
          </Form.Actions>
        </form>
      </section>
    </div>
  )
}

function MemoryPagination({ pagination }: { pagination: MemoriesPayload["pagination"] }) {
  const { t } = useT("agent_memory")
  const location = useLocation()
  const navigate = useNavigate()
  if (pagination.total_pages <= 1) return null

  const firstItem = (pagination.page - 1) * pagination.per_page + 1
  const lastItem = Math.min(pagination.page * pagination.per_page, pagination.total)

  function go(page: number) {
    const params = new URLSearchParams(location.search)
    params.set("page", String(page))
    navigate({ pathname: location.pathname, search: `?${params.toString()}` })
  }

  return (
    <div className="flex items-center justify-between text-sm text-gray-600 dark:text-gray-400">
      <span>{t("showing", { first: firstItem, last: lastItem, total: pagination.total })}</span>
      <div className="flex gap-2">
        {pagination.page > 1 ? (
          <Button onClick={() => go(pagination.page - 1)} size="sm" variant="secondary">
            {t("previous")}
          </Button>
        ) : (
          <span className={buttonClasses("secondary", "sm", "opacity-50")}>{t("previous")}</span>
        )}
        {pagination.page < pagination.total_pages ? (
          <Button onClick={() => go(pagination.page + 1)} size="sm" variant="secondary">
            {t("next")}
          </Button>
        ) : (
          <span className={buttonClasses("secondary", "sm", "opacity-50")}>{t("next")}</span>
        )}
      </div>
    </div>
  )
}

function KindBadge({ kind }: { kind: string }) {
  const { t } = useT("agent_memory")
  return (
    <span className={`inline-flex whitespace-nowrap rounded px-2 py-0.5 text-xs font-medium ring-1 ${kindClasses[kind] || kindClasses.reference}`}>
      {kindLabel(kind, t)}
    </span>
  )
}

function kindLabel(kind: string, t: (key: string) => string) {
  const key = kindKeys[kind]
  return key ? t(key) : kind
}

function MemoriesError({ error }: { error: unknown }) {
  const { t } = useT("agent_memory")
  return <Notice tone="danger">{errorMessage(error, "Unable to load memories.")}</Notice>
}

function errorMessage(error: unknown, fallback: string) {
  if (error instanceof ApiError) return error.message
  if (error instanceof Error) return error.message
  return fallback
}

export default MemoriesRoute
