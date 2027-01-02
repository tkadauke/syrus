import { revision, sectionText, useDocumentContext } from "./documentContext"
import { PluginBacklinks } from "@app/components/PluginBacklinks"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useCallback, useEffect, useMemo, useRef, useState, type ChangeEvent, type KeyboardEvent, type ReactNode } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import { Button, buttonClasses } from "@app/components/Button"
import { AdminSmartFolderNav } from "@app/components/AdminSmartFolderNav"
import { CopyableSlug } from "@app/components/CopyableSlug"
import { DismissButton } from "@app/components/DismissButton"
import { FilterBar } from "@app/components/FilterBar"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { DataTable, Notice, Page, PageHeading, Section, SectionHeading, Text, type DataTableSortDirection } from "@app/components/ui"
import { DataTableColumnCells, DataTableColumnHeaderRow, DataTableColumnMenu, type DataTableColumnDef } from "@app/components/dataTable"
import { TonePill } from "@app/components/StatusPill"
import { NoticeToast } from "@app/components/NoticeToast"
import { RepositoryPageShell } from "@app/components/RepositoryPageShell"
import { RepositorySlugLink, useMediaQuery } from "@app/routes/dashboard/components"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { fetchRepositories } from "@app/api/repositories"
import { errorMessage } from "@app/lib/errorMessage"
import { Markdown, renderLightMarkdown } from "@app/lib/Markdown"
import { routePrefix } from "@app/lib/routing"
import { useDismissiblePopup } from "@app/lib/useDismissiblePopup"
import { useT } from "@app/hooks/useT"
import {
  acceptDesignDocSuggestion,
  createDesignDoc,
  createDesignDocComment,
  createDesignDocSuggestion,
  fetchDesignDoc,
  fetchDesignDocs,
  fetchDesignDocVersions,
  fetchDesignDocVersionThreads,
  fetchRepositoryDesignDocs,
  rejectDesignDocSuggestion,
  resolveDesignDocThread,
  updateDesignDoc,
  updateDesignDocPreferences,
  type DesignDocDetail,
  type DesignDocSuggestion,
  type DesignDocThread,
  type DesignDocSummary,
  type DesignDocVersion,
  type DesignDocWritePayload,
  type RepositoryDesignDocsPayload
} from "../api/designDocs"
import {
  applyDesignDocFormattingCommand,
  canApplyDesignDocFormattingCommand,
  type DesignDocFormattingCommand,
  type DesignDocFormattingSelection
} from "./designDocFormattingCommands"
import { computeRailLayout, RAIL_CARD_GAP, type RailLayout } from "./designDocRailLayout"

type SurfaceMode = "index" | "repository" | "show" | "chat"
type EditorMode = "rich_text" | "markdown"
type ChangeMode = "edit" | "suggest"
type SelectionRange = { start: number; end: number; text: string; selectedText: string; rect: SelectionRect | null }
type SelectionRect = { top: number; left: number; width: number; containerWidth: number }
type InlineToken = { kind: "text" | "code" | "strong" | "emphasis" | "strike" | "link"; text: string; sourceStart: number; href?: string }
type InlineSuggestionPart = { kind: "equal" | "delete" | "insert"; text: string }
type WysiwygRenderContext = { renderedSuggestionIds: Set<string>; renderedWholeSuggestionIds: Set<string> }
type WysiwygFenceStart = { marker: string; languageHint: string | null }
type ToolbarBlockCommand = "paragraph" | "heading_1" | "heading_2" | "heading_3" | "heading_4" | "blockquote" | "fenced_code"
type ReviewScrollSnapshot = { windowScrollX: number; windowScrollY: number; markdownScrollTop: number }
type AutosaveSnapshot = { title: string; markdown: string; fingerprint: string; changeMode: ChangeMode }
type AnchorHighlight = {
  id: string
  kind: "thread" | "suggestion"
  threadId?: number
  suggestionId?: number
  originalMarkdown?: string
  proposedMarkdown?: string
  renderMode?: "inline" | "block"
  suggestionState?: string
  status: string
  start: number
  end: number
}
type RailEntry =
  | { kind: "thread"; id: string; anchorStart: number; thread: DesignDocThread }
  | { kind: "suggestion"; id: string; anchorStart: number; suggestion: DesignDocSuggestion }
type DesignDocT = ReturnType<typeof useT>["t"]
type DesignDocColumnOption = { key: string; title: string }
type DesignDocSort = RepositoryDesignDocsPayload["sort"]

const INLINE_SUGGESTION_DIFF_MAX_CHARS = 1600
const INLINE_SUGGESTION_DIFF_MAX_TOKENS = 360

export function DesignDocsSurface({
  chatId,
  compact = false,
  designDocIds,
  initialDesignDocId,
  initialDesignDocs = [],
  mode,
  repositoryId
}: {
  chatId?: number
  compact?: boolean
  designDocIds?: number[]
  initialDesignDocId?: number
  initialDesignDocs?: DesignDocSummary[]
  mode: SurfaceMode
  repositoryId?: string | number
}) {
  const params = useParams()
  const { t } = useT("design_docs")
  const { t: tNav } = useT("nav")
  const location = useLocation()
  const navigate = useNavigate()
  const prefix = routePrefix(location.pathname)
  const id = mode === "chat" ? null : params.id
  const search = location.search
  const [selectedId, setSelectedId] = useState<string | number | null>(id || initialDesignDocId || null)
  const effectiveId = id || selectedId
  const queryClient = useQueryClient()
  const showIndexControls = mode === "index" || mode === "repository"
  const showPageHeader = showIndexControls
  const indexQuery = useQuery({
    queryKey: mode === "repository" ? ["design_docs", "repository", String(repositoryId), search] : ["design_docs", search],
    queryFn: () => (mode === "repository" && repositoryId ? fetchRepositoryDesignDocs(repositoryId, search) : fetchDesignDocs(search)),
    enabled: showIndexControls
  })
  const repositoryPayload = mode === "repository" ? (indexQuery.data as RepositoryDesignDocsPayload | undefined) : undefined
  const detailQuery = useQuery({
    queryKey: ["design_docs", "detail", String(effectiveId || "")],
    queryFn: () => fetchDesignDoc(effectiveId || ""),
    enabled: Boolean(effectiveId) && !showIndexControls
  })
  const repositoriesQuery = useQuery({
    queryKey: ["repositories"],
    queryFn: () => fetchRepositories(),
    staleTime: 60_000
  })
  const [notice, setNotice] = useState<string | null>(null)
  const docs = useMemo(
    () => (mode === "chat" ? scopeDocs(initialDesignDocs, chatId, designDocIds) : scopeDocs(indexQuery.data?.design_docs ?? [], chatId, designDocIds)),
    [chatId, designDocIds, indexQuery.data, initialDesignDocs, mode]
  )
  const docsLoading = mode === "chat" ? false : indexQuery.isPending
  const selectedDoc = detailQuery.data?.design_doc ?? null
  const repositoryOptions = repositoriesQuery.data?.active_repositories ?? []
  const currentFilter = indexQuery.data?.filter ?? { and: [] }
  const activeSmartFolderId = smartFolderIdFromSearch(search) ?? indexQuery.data?.active_smart_folder_id ?? null
  const docPath = (docId: string | number) => `${prefix}/design_docs/${docId}${search}`
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)
  const isNarrowViewport = useMediaQuery("(max-width: 767px)", false)
  const narrowView = compact || isNarrowViewport
  const sidebarOwnsDesktopFolders = mode === "index" && isDesktop
  const showDesktopInlineFolders = showIndexControls && isDesktop && !sidebarOwnsDesktopFolders
  const filterBar = showIndexControls ? (
    <div data-testid="design-docs-filter-bar">
      <FilterBar
        filter={currentFilter}
        filterSchema={indexQuery.data?.filter_schema ?? []}
        pathname={location.pathname}
        search={search}
        suggestionSearch={{ surface: "dashboard", subject: "design_doc" }}
      />
    </div>
  ) : null
  const smartFolders = showIndexControls ? (
    <AdminSmartFolderNav
      activeFolderId={activeSmartFolderId}
      allLabel={t("smart_folder_all")}
      allPath={mode === "repository" ? location.pathname : "/design_docs"}
      allowSaveWithoutActiveFolder
      ariaLabel={t("smart_folders_aria")}
      currentFilter={currentFilter}
      folders={indexQuery.data?.smart_folders ?? []}
      heading={t("smart_folders_heading")}
      onMutationSuccess={() => {
        void queryClient.invalidateQueries({ queryKey: ["design_docs"] })
      }}
      prefix={prefix}
      queryKey={["design_docs"]}
      subjectType="design_doc"
    />
  ) : null
  const mobileFolderLabel = indexQuery.data?.smart_folders.find((folder) => folder.id === activeSmartFolderId)?.name ?? t("smart_folder_all")

  useEffect(() => {
    if (mode !== "chat") return

    setSelectedId(initialDesignDocId || null)
  }, [initialDesignDocId, mode])

  const createMutation = useMutation({
    mutationFn: () =>
      createDesignDoc({
        title: t("new_doc_title"),
        markdown: t("new_doc_markdown"),
        visibility: "private",
        state: "draft",
        origin_chat_session_id: chatId,
        repository_ids: repositoryId ? [Number(repositoryId)] : []
      }),
    onMutate: () => setNotice(null),
    onSuccess: (payload) => {
      void queryClient.invalidateQueries({ queryKey: ["design_docs"] })
      setNotice(t("notice_created"))
      if (mode === "chat") setSelectedId(payload.design_doc.id)
      else navigate(docPath(payload.design_doc.id))
    },
    onError: (error) => setNotice(errorMessage(error, t("error_create")))
  })

  const content = (
    <>
      {showPageHeader ? (
        <header className={`flex flex-wrap items-center justify-between gap-3 ${mode === "index" ? "max-md:px-4 max-md:pt-4" : ""}`}>
          <div>
            {compact ? <SectionHeading>{t("title")}</SectionHeading> : <PageHeading>{t("title")}</PageHeading>}
            <Page.Description>{mode === "repository" ? t("repository_description") : t("index_description")}</Page.Description>
          </div>
          <div className="flex items-center gap-2">
            <DesignDocsColumnsMenu controls={indexQuery.data?.controls ?? null} preferences={indexQuery.data?.preferences ?? null} />
            <Button disabled={createMutation.isPending} onClick={() => createMutation.mutate()} size="sm">
              {t("new_doc")}
            </Button>
          </div>
        </header>
      ) : null}
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} persistent={createMutation.isError} tone={createMutation.isError ? "error" : "notice"} />
      {isDesktop ? (
        filterBar
      ) : showIndexControls ? (
        <div className="px-0">
          <details className="group rounded border border-border bg-surface">
            <summary className="flex cursor-pointer list-none items-center justify-between gap-3 px-4 py-3 text-sm font-medium text-gray-700 dark:text-gray-200">
              <span className="min-w-0 truncate">{mobileFolderLabel}</span>
              <span className="text-gray-400 group-open:hidden dark:text-gray-500">{tNav("filters_layout.show")}</span>
              <span className="hidden text-gray-400 group-open:inline dark:text-gray-500">{tNav("filters_layout.hide")}</span>
            </summary>
            <div className="space-y-4 border-t border-gray-200 p-4 dark:border-gray-700">
              {filterBar}
              {smartFolders}
            </div>
          </details>
        </div>
      ) : null}
      {showIndexControls ? (
        <div className={`grid min-h-0 gap-4 ${showDesktopInlineFolders ? "lg:grid-cols-[16rem_minmax(0,1fr)]" : "grid-cols-1"}`}>
          {showDesktopInlineFolders ? smartFolders : null}
          <DesignDocsIndexTable
            constrainedColumns={showDesktopInlineFolders}
            controls={indexQuery.data?.controls ?? null}
            docs={docs}
            loading={docsLoading}
            onSelect={(docId) => navigate(docPath(docId))}
            prefix={prefix}
            preferences={indexQuery.data?.preferences ?? null}
            pagination={indexQuery.data?.pagination ?? null}
            sort={indexQuery.data?.sort ?? null}
          />
        </div>
      ) : (
        <section className="min-w-0">
          {detailQuery.isError ? <Panel tone="error">{errorMessage(detailQuery.error, t("error_load_doc"))}</Panel> : null}
          {!effectiveId && !detailQuery.isError ? <Panel>{mode === "chat" ? t("empty_chat") : t("select_doc")}</Panel> : null}
          {detailQuery.isPending && effectiveId ? <Panel>{t("loading_doc")}</Panel> : null}
          {selectedDoc ? (
            <DesignDocEditor
              compact={compact}
              doc={selectedDoc}
              key={selectedDoc.id}
              mode={mode}
              narrowView={narrowView}
              repositories={repositoryOptions.map((repository) => ({ id: repository.id, slug: repository.slug }))}
              onDocChange={(nextDoc, message) => {
                queryClient.setQueryData(["design_docs", "detail", String(nextDoc.id)], { design_doc: nextDoc })
                void queryClient.invalidateQueries({
                  predicate: (query) => query.queryKey[0] === "design_docs" && query.queryKey[1] !== "detail" && query.queryKey[1] !== "versions"
                })
                if (message) setNotice(message)
              }}
            />
          ) : null}
        </section>
      )}
    </>
  )

  if (mode === "repository") {
    return (
      <RepositoryPageShell
        activeTab="design_docs.repository"
        ariaLabel={t("aria_page")}
        heading={
          repositoryPayload ? (
            <PageHeading mono>
              <Link className="hover:underline" to={`${prefix}${repositoryPayload.repository.repository_path}`}>
                {repositoryPayload.repository.slug}
              </Link>
            </PageHeading>
          ) : null
        }
        prefix={prefix}
      >
        {content}
      </RepositoryPageShell>
    )
  }

  return (
    <main aria-label={t("aria_page")} className={compact ? "space-y-4" : "mx-auto max-w-[96rem] space-y-6 p-0 md:p-6"}>
      {content}
    </main>
  )
}

function DesignDocsColumnsMenu({
  controls,
  preferences
}: {
  controls: RepositoryDesignDocsPayload["controls"] | null
  preferences: RepositoryDesignDocsPayload["preferences"] | null
}) {
  const { t } = useT("design_docs")
  const queryClient = useQueryClient()
  const isDesktop = useMediaQuery("(min-width: 768px)", true)
  const optionalColumns = controls?.columns.optional ?? defaultDesignDocOptionalColumns(t)
  const updatePreferences = useMutation({
    mutationFn: (input: Parameters<typeof updateDesignDocPreferences>[0]) => updateDesignDocPreferences(input),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["design_docs"] })
    }
  })

  if (!isDesktop) return null

  const columns = designDocColumnDefinitions({
    onSelect: () => undefined,
    optionalColumns,
    prefix: "",
    requiredColumns: controls?.columns.required ?? [{ key: "title", title: t("columns.title") }],
    t
  })

  return (
    <DataTableColumnMenu
      columns={columns}
      downLabel={t("columns.down")}
      error={updatePreferences.isError ? updatePreferences.error : undefined}
      errorFallback={t("columns.error_update")}
      menuId="design-docs-columns-menu"
      moveDownLabel={(title) => t("columns.move_down", { title })}
      moveUpLabel={(title) => t("columns.move_up", { title })}
      onChange={(next) => updatePreferences.mutate({ visible_columns: next })}
      order={preferences?.visible_columns}
      pending={updatePreferences.isPending}
      triggerAriaLabel={t("columns.menu")}
      upLabel={t("columns.up")}
      visibleLabel={t("columns.visible")}
    />
  )
}

function DesignDocsIndexTable({
  constrainedColumns,
  controls,
  docs,
  loading,
  onSelect,
  prefix,
  preferences,
  pagination,
  sort
}: {
  constrainedColumns: boolean
  controls: RepositoryDesignDocsPayload["controls"] | null
  docs: DesignDocSummary[]
  loading: boolean
  onSelect: (id: number) => void
  prefix: string
  preferences: RepositoryDesignDocsPayload["preferences"] | null
  pagination: RepositoryDesignDocsPayload["pagination"] | null
  sort: RepositoryDesignDocsPayload["sort"] | null
}) {
  const { t } = useT("design_docs")
  const isDesktop = useMediaQuery("(min-width: 768px)", true)
  const requiredColumns = controls?.columns.required ?? [{ key: "title", title: t("columns.title") }]
  const optionalColumns = controls?.columns.optional ?? defaultDesignDocOptionalColumns(t)
  const columns = designDocColumnDefinitions({ constrained: constrainedColumns, onSelect, optionalColumns, prefix, requiredColumns, t })
  const location = useLocation()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const updatePreferences = useMutation({
    mutationFn: (input: Parameters<typeof updateDesignDocPreferences>[0]) => updateDesignDocPreferences(input),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["design_docs"] })
    }
  })
  const activeSort = sort ?? DEFAULT_DESIGN_DOC_SORT

  if (loading) return <Panel>{t("loading_docs")}</Panel>
  if (docs.length === 0) return <Panel>{t("empty_filtered")}</Panel>

  return (
    <section className="min-w-0 space-y-3" aria-label={t("index_aria")}>
      {isDesktop ? (
        <DataTable.Root className="text-left text-sm" data-testid="design-docs-table">
          <DataTable.Header>
            <DataTableColumnHeaderRow
              columns={columns}
              onReorder={(next) => updatePreferences.mutate({ visible_columns: next })}
              onSort={(column) => navigate(designDocSortLink(location.pathname, location.search, activeSort, column))}
              order={preferences?.visible_columns}
              reorderDisabled={updatePreferences.isPending}
              sortColumn={activeSort.column}
              sortDirection={designDocSortDirection(activeSort)}
            />
          </DataTable.Header>
          <DataTable.Body>
            {docs.map((doc) => (
              <DataTable.Row
                aria-label={`${doc.display_id} ${doc.title}`}
                className="cursor-pointer align-top hover:bg-gray-50 focus:bg-gray-50 focus:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:hover:bg-gray-800/70 dark:focus:bg-gray-800/70"
                key={doc.id}
                onClick={() => onSelect(doc.id)}
                onKeyDown={(event) => {
                  if (event.key === "Enter" || event.key === " ") {
                    event.preventDefault()
                    onSelect(doc.id)
                  }
                }}
                role="link"
                tabIndex={0}
              >
                <DataTableColumnCells columns={columns} order={preferences?.visible_columns} row={doc} />
              </DataTable.Row>
            ))}
          </DataTable.Body>
        </DataTable.Root>
      ) : (
        <div className="overflow-hidden rounded border border-gray-200 bg-white dark:border-gray-700 dark:bg-gray-900" data-testid="design-docs-mobile-list">
          {docs.map((doc) => (
            <button
              className="block w-full border-b border-gray-100 p-3 text-left last:border-b-0 hover:bg-gray-50 focus:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:border-gray-800 dark:hover:bg-gray-800/70"
              key={doc.id}
              onClick={() => onSelect(doc.id)}
              type="button"
            >
              <div className="flex items-start justify-between gap-3">
                <div className="min-w-0">
                  <p className="truncate text-sm font-semibold text-gray-900 dark:text-gray-100">{doc.title}</p>
                  <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{doc.display_id}</p>
                </div>
                <StatusLabel value={doc.state} />
              </div>
              <p className="mt-2 truncate text-xs text-gray-500 dark:text-gray-400">{repositoryLabel(doc, t)}</p>
              <p className="mt-1 truncate text-xs text-gray-500 dark:text-gray-400">{doc.owner?.name ?? t("unknown_owner")}</p>
            </button>
          ))}
        </div>
      )}
      {pagination && pagination.total_pages > 1 ? (
        <nav aria-label={t("pagination_aria")} className="flex items-center justify-end gap-3 text-sm text-text-secondary">
          {pagination.page > 1 ? (
            <Link className={buttonClasses("secondary", "sm")} to={designDocPageLink(location.pathname, location.search, pagination.page - 1)}>
              {t("pagination_previous")}
            </Link>
          ) : null}
          <span>{t("pagination_page", { page: pagination.page, total: pagination.total_pages })}</span>
          {pagination.page < pagination.total_pages ? (
            <Link className={buttonClasses("secondary", "sm")} to={designDocPageLink(location.pathname, location.search, pagination.page + 1)}>
              {t("pagination_next")}
            </Link>
          ) : null}
        </nav>
      ) : null}
    </section>
  )
}

function defaultDesignDocOptionalColumns(t: DesignDocT) {
  return [
    { key: "state", title: t("columns.state") },
    { key: "repository", title: t("columns.repository") },
    { key: "owner", title: t("columns.owner") },
    { key: "collaborators", title: t("columns.collaborators") },
    { key: "comments", title: t("columns.comments") },
    { key: "latest_version", title: t("columns.latest_version") },
    { key: "updated_at", title: t("columns.updated_at") },
    { key: "actions", title: t("columns.actions") }
  ]
}

function designDocColumnDefinitions({
  constrained,
  onSelect,
  optionalColumns,
  prefix,
  requiredColumns,
  t
}: {
  constrained?: boolean
  onSelect: (id: number) => void
  optionalColumns: DesignDocColumnOption[]
  prefix: string
  requiredColumns: DesignDocColumnOption[]
  t: DesignDocT
}): DataTableColumnDef<DesignDocSummary>[] {
  const allColumns = [...requiredColumns, ...optionalColumns]
  return allColumns.map((column) => {
    const definition: DataTableColumnDef<DesignDocSummary> = {
      key: column.key,
      label: column.title,
      required: requiredColumns.some((required) => required.key === column.key),
      sortKey: designDocSortKey(column.key),
      responsiveClassName: designDocColumnResponsiveClass(column.key, constrained),
      headClassName: designDocColumnWidth(column.key),
      cellClassName: `${designDocColumnWidth(column.key)} align-top`,
      renderCell: (doc) => designDocCellContent(column.key, doc, onSelect, prefix, t)
    }
    if (column.key === "actions") {
      definition.pin = "end"
      definition.align = "right"
    }
    return definition
  })
}

function designDocCellContent(column: string, doc: DesignDocSummary, onSelect: (id: number) => void, prefix: string, t: DesignDocT): ReactNode {
  if (column === "title") {
    return (
      <div className="min-w-0">
        <div className="flex items-center gap-1.5">
          <span className="shrink-0" onClick={(event) => event.stopPropagation()}>
            <CopyableSlug className="text-xs" slug={doc.display_id} />
          </span>
          <button
            className="max-w-full truncate rounded-sm text-left text-sm font-semibold leading-snug text-brand underline focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
            onClick={(event) => {
              event.stopPropagation()
              onSelect(doc.id)
            }}
            title={doc.title}
            type="button"
          >
            {doc.title}
          </button>
        </div>
        {doc.preview_text ? (
          <p className="mt-1 line-clamp-2 text-xs leading-5 text-gray-500 dark:text-gray-400">{renderLightMarkdown(doc.preview_text)}</p>
        ) : null}
      </div>
    )
  }
  if (column === "state") return <StatusLabel value={doc.state} />
  if (column === "repository") {
    if (doc.repositories.length === 0) return <span className="block truncate text-gray-700 dark:text-gray-200">{t("no_repositories")}</span>

    return (
      <span className="block truncate" onClick={(event) => event.stopPropagation()}>
        {doc.repositories.map((repository, index) => (
          <span key={repository.id}>
            {index > 0 ? ", " : null}
            <RepositorySlugLink prefix={prefix} repository={repository} />
          </span>
        ))}
      </span>
    )
  }
  if (column === "owner") return <span className="block truncate text-gray-700 dark:text-gray-200">{doc.owner?.name ?? t("unknown_owner")}</span>
  if (column === "collaborators")
    return <span className="block truncate text-gray-600 dark:text-gray-300">{doc.collaborators?.map((user) => user.name).join(", ") || t("none")}</span>
  if (column === "comments") return <span className="tabular-nums text-gray-700 dark:text-gray-200">{doc.comments_count ?? 0}</span>
  if (column === "latest_version")
    return <span className="tabular-nums text-gray-700 dark:text-gray-200">{doc.current_version_number ? `v${doc.current_version_number}` : t("none")}</span>
  if (column === "updated_at") return <RelativeTimestamp value={doc.updated_at} />
  if (column === "actions") {
    return (
      <Button
        onClick={(event) => {
          event.stopPropagation()
          onSelect(doc.id)
        }}
        size="sm"
        variant="secondary"
      >
        {t("open")}
      </Button>
    )
  }

  return null
}

function designDocSortKey(column: string) {
  return {
    title: "title",
    state: "state",
    updated_at: "updated_at"
  }[column]
}

function designDocColumnWidth(column: string) {
  return (
    {
      title: "w-[28%]",
      state: "w-[7rem]",
      repository: "w-[10rem]",
      owner: "w-[8rem]",
      collaborators: "w-[12rem]",
      comments: "w-[6rem]",
      latest_version: "w-[7rem]",
      updated_at: "w-[9rem]",
      actions: "w-[6rem]"
    }[column] ?? ""
  )
}

function designDocColumnResponsiveClass(column: string, constrained = false) {
  const constrainedColumns: Record<string, string> = {
    repository: "hidden 2xl:table-cell",
    owner: "hidden 2xl:table-cell",
    collaborators: "hidden 2xl:table-cell",
    latest_version: "hidden 2xl:table-cell"
  }
  const defaultColumns: Record<string, string> = {
    collaborators: "hidden 2xl:table-cell",
    latest_version: "hidden 2xl:table-cell"
  }

  return (constrained ? constrainedColumns : defaultColumns)[column]
}

const DEFAULT_DESIGN_DOC_SORT: DesignDocSort = { column: "updated_at", direction: "desc" }

function designDocSortLink(pathname: string, search: string, sort: DesignDocSort, column: string) {
  const params = new URLSearchParams(search)
  const nextDirection = sort.column === column && sort.direction === "asc" ? "desc" : "asc"
  params.set("sort", column)
  params.set("direction", nextDirection)
  return `${pathname}?${params.toString()}`
}

function designDocPageLink(pathname: string, search: string, page: number) {
  const params = new URLSearchParams(search)
  params.set("page", String(page))
  return `${pathname}?${params.toString()}`
}

function designDocSortDirection(sort: DesignDocSort): DataTableSortDirection {
  return sort.direction === "asc" ? "ascending" : "descending"
}

function repositoryLabel(doc: DesignDocSummary, t: DesignDocT) {
  return doc.repositories.map((repository) => repository.slug).join(", ") || t("no_repositories")
}

function persistedDraftFingerprint(docId: string | number, title: string, markdown: string) {
  return `${docId}:${title}:${markdown}`
}

function applyWriteDelta(doc: DesignDocDetail, payload: DesignDocWritePayload, canonical: Partial<Pick<DesignDocDetail, "title" | "rendered_markdown">> = {}) {
  if (payload.design_doc) return payload.design_doc

  const threads = payload.thread ? [...doc.threads.filter((thread) => thread.id !== payload.thread?.id), payload.thread] : doc.threads
  let suggestions = doc.suggestions
  if (payload.suggestion) {
    const suggestion = {
      ...payload.suggestion,
      thread: payload.suggestion.thread_id == null ? null : (threads.find((thread) => thread.id === payload.suggestion?.thread_id) ?? null)
    }
    suggestions = [...suggestions.filter((candidate) => candidate.id !== suggestion.id), suggestion]
  }
  return {
    ...doc,
    ...(payload.suggestion || payload.mode === "suggestion" ? {} : canonical),
    current_version_number: payload.version?.version_number ?? doc.current_version_number,
    sections: payload.sections ?? doc.sections,
    canonical_revision: payload.canonical_revision,
    threads,
    suggestions
  }
}

function emptySelection(): SelectionRange {
  return { start: 0, end: 0, text: "", selectedText: "", rect: null }
}

function DesignDocEditor({
  compact,
  doc,
  mode,
  narrowView,
  repositories,
  onDocChange
}: {
  compact: boolean
  doc: DesignDocDetail
  mode: SurfaceMode
  narrowView: boolean
  repositories: Array<{ id: number; slug: string }>
  onDocChange: (doc: DesignDocDetail, message?: string) => void
}) {
  const { t } = useT("design_docs")
  const [draft, setDraft] = useState(doc.rendered_markdown)
  const [editorMode, setEditorMode] = useState<EditorMode>("rich_text")
  const [title, setTitle] = useState(doc.title)
  const [summary, setSummary] = useState("")
  const [summaryVisible, setSummaryVisible] = useState(false)
  const [selection, setSelection] = useState<SelectionRange>(emptySelection)
  const [focusedThreadId, setFocusedThreadId] = useState<number | null>(null)
  const [focusedSuggestionId, setFocusedSuggestionId] = useState<number | null>(null)
  const [replyBodies, setReplyBodies] = useState<Record<number, string>>({})
  const replyPendingRef = useRef(false)
  const [collaborators, setCollaborators] = useState(doc.collaborators.map((user) => user.id).join(", "))
  const [repoIds, setRepoIds] = useState(doc.repositories.map((repository) => String(repository.id)))
  const [repositoryPickerOpen, setRepositoryPickerOpen] = useState(false)
  const [shareOpen, setShareOpen] = useState(false)
  const [versionsOpen, setVersionsOpen] = useState(false)
  const [selectedVersionId, setSelectedVersionId] = useState("current")
  const [markdownScrollTop, setMarkdownScrollTop] = useState(0)
  const [forceEditable, setForceEditable] = useState(false)
  const [narrowDrawerOpen, setNarrowDrawerOpen] = useState(false)
  const [narrowDrawerDismissed, setNarrowDrawerDismissed] = useState(false)
  const editingLocked = narrowView && !forceEditable
  const isArchived = doc.state === "archived"
  const canWriteCanonical = !isArchived && doc.permissions.can_write_canonical
  const canSuggest = !isArchived && doc.permissions.can_suggest
  const canReviewSuggestions = !isArchived && doc.permissions.can_review_suggestions
  const canArchive = !isArchived && doc.permissions.can_archive
  const canUnarchive = isArchived && doc.permissions.can_unarchive
  const [changeMode, setChangeMode] = useState<ChangeMode>(canWriteCanonical ? "edit" : "suggest")
  const effectiveChangeMode: ChangeMode = canWriteCanonical ? changeMode : "suggest"
  const saveLabel = effectiveChangeMode === "edit" ? t("save") : t("suggest_changes")
  const saveDisabled = effectiveChangeMode === "suggest" && !canSuggest
  const textareaRef = useRef<HTMLTextAreaElement | null>(null)
  const wysiwygRef = useRef<HTMLDivElement | null>(null)
  const readOnlyBodyRef = useRef<HTMLDivElement | null>(null)
  const markdownMirrorRef = useRef<HTMLDivElement | null>(null)
  const wysiwygRenderRef = useRef<{ highlights: AnchorHighlight[]; focusedThreadId: number | null; focusedSuggestionId: number | null }>({
    highlights: [],
    focusedThreadId: null,
    focusedSuggestionId: null
  })
  const editorShellRef = useRef<HTMLDivElement | null>(null)
  const newThreadComposerRef = useRef<HTMLInputElement | null>(null)
  const railLayoutFrameRef = useRef<number | null>(null)
  const selectionReadFrameRef = useRef<number | null>(null)
  const threadRefs = useRef<Record<number, HTMLDivElement | null>>({})
  const suggestionRefs = useRef<Record<number, HTMLDivElement | null>>({})
  const railStackRef = useRef<HTMLDivElement | null>(null)
  const railContainerRef = useRef<HTMLDivElement | null>(null)
  const persistedDraftRef = useRef(persistedDraftFingerprint(doc.id, doc.title, doc.rendered_markdown))
  const canonicalRevisionRef = useRef(doc.canonical_revision)
  const autosaveAttemptFingerprintRef = useRef<string | null>(null)
  const autosavePromiseRef = useRef<Promise<DesignDocWritePayload> | null>(null)
  const autosaveTimeoutRef = useRef<number | null>(null)
  const reviewQueueRef = useRef<Promise<unknown>>(Promise.resolve())
  const reviewFlushPromiseRef = useRef<Promise<void> | null>(null)
  const reviewInProgressRef = useRef(false)
  const [reviewInProgress, setReviewInProgress] = useState(false)
  const failedAutosaveFingerprintRef = useRef<string | null>(null)
  const [autosaveError, setAutosaveError] = useState<string | null>(null)
  const [writeError, setWriteError] = useState<string | null>(null)
  const handleWriteError = useCallback(
    (error: unknown) => {
      setWriteError(errorMessage(error, t("error_write")))
    },
    [t]
  )
  const versions = useQuery({
    queryKey: ["design_docs", "versions", String(doc.id)],
    queryFn: () => fetchDesignDocVersions(doc.id),
    enabled: versionsOpen
  })
  const isViewingHistoricalVersion = selectedVersionId !== "current"
  const versionThreadsQuery = useQuery({
    queryKey: ["design_docs", "version_threads", String(doc.id), selectedVersionId],
    queryFn: () => fetchDesignDocVersionThreads(doc.id, selectedVersionId),
    enabled: isViewingHistoricalVersion
  })
  const saveMutation = useMutation({
    mutationFn: () =>
      effectiveChangeMode === "edit"
        ? updateDesignDoc(doc.id, {
            title,
            markdown: draft,
            base_revision: canonicalRevisionRef.current,
            change_summary: summary,
            checkpoint: true
          })
        : createDesignDocSuggestion(doc.id, {
            start_offset: 0,
            end_offset: doc.rendered_markdown.length,
            original_markdown: doc.rendered_markdown,
            proposed_markdown: draft,
            change_summary: summary
          }),
    onMutate: () => setWriteError(null),
    onSuccess: (payload) => {
      canonicalRevisionRef.current = payload.canonical_revision ?? payload.design_doc?.canonical_revision
      failedAutosaveFingerprintRef.current = null
      setAutosaveError(null)
      persistedDraftRef.current = persistedDraftFingerprint(doc.id, title, draft)
      setSummary("")
      setSummaryVisible(false)
      const nextDoc = applyWriteDelta(doc, payload, { title, rendered_markdown: draft })
      onDocChange(nextDoc, effectiveChangeMode === "suggest" || payload.mode === "suggestion" ? t("notice_saved_suggestion") : t("notice_saved"))
    },
    onError: handleWriteError
  })
  const autosaveMutation = useMutation({
    mutationFn: (snapshot: AutosaveSnapshot) => {
      autosaveAttemptFingerprintRef.current = snapshot.fingerprint
      return snapshot.changeMode === "edit"
        ? updateDesignDoc(doc.id, {
            title: snapshot.title,
            markdown: snapshot.markdown,
            base_revision: canonicalRevisionRef.current
          })
        : createDesignDocSuggestion(doc.id, {
            start_offset: 0,
            end_offset: doc.rendered_markdown.length,
            original_markdown: doc.rendered_markdown,
            proposed_markdown: snapshot.markdown,
            autosave: true
          })
    },
    onSuccess: (payload, snapshot) => {
      canonicalRevisionRef.current = payload.canonical_revision ?? payload.design_doc?.canonical_revision
      failedAutosaveFingerprintRef.current = null
      setAutosaveError(null)
      persistedDraftRef.current = snapshot.fingerprint
      onDocChange(applyWriteDelta(doc, payload, { title: snapshot.title, rendered_markdown: snapshot.markdown }))
    },
    onError: (error) => {
      failedAutosaveFingerprintRef.current = autosaveAttemptFingerprintRef.current
      setAutosaveError(errorMessage(error, t("error_write")))
    }
  })
  const metadataMutation = useMutation({
    mutationFn: (input: {
      visibility?: "private" | "public"
      state?: "draft" | "accepted" | "archived"
      repository_ids?: number[]
      collaborator_user_ids?: number[]
    }) =>
      updateDesignDoc(doc.id, { ...input, base_revision: canonicalRevisionRef.current }).then(async (payload) => {
        if (payload.design_doc) return payload

        const { design_doc } = await fetchDesignDoc(doc.id)
        return { ...payload, design_doc }
      }),
    onMutate: () => setWriteError(null),
    onSuccess: (payload) => {
      const refreshedDoc = payload.design_doc
      if (!refreshedDoc) return

      canonicalRevisionRef.current = refreshedDoc.canonical_revision
      setCollaborators(refreshedDoc.collaborators.map((user) => user.id).join(", "))
      setRepoIds(refreshedDoc.repositories.map((repository) => String(repository.id)))
      onDocChange(refreshedDoc, t("notice_controls_updated"))
    },
    onError: handleWriteError
  })
  const commentMutation = useMutation({
    mutationFn: (body: string) => createDesignDocComment(doc.id, { body, ...anchorPayload(selection) }),
    onMutate: () => setWriteError(null),
    onSuccess: (payload) => {
      setSelection(emptySelection())
      onDocChange(applyWriteDelta(doc, payload), t("notice_comment_added"))
    },
    onError: handleWriteError
  })
  const replyMutation = useMutation({
    mutationFn: ({ threadId, body }: { threadId: number; body: string }) => createDesignDocComment(doc.id, { thread_id: threadId, body }),
    onMutate: () => setWriteError(null),
    onSuccess: (payload, variables) => {
      setReplyBodies((current) => ({ ...current, [variables.threadId]: "" }))
      onDocChange(applyWriteDelta(doc, payload), t("notice_reply_added"))
    },
    onError: handleWriteError
  })
  const reviewMutation = useMutation({
    mutationFn: ({ id, decision, snapshot }: { id: number; decision: "accept" | "reject"; snapshot: AutosaveSnapshot }) => {
      reviewFlushPromiseRef.current ??= (async () => {
        await autosavePromiseRef.current
        if (snapshot.fingerprint === persistedDraftRef.current) return
        if (snapshot.fingerprint === failedAutosaveFingerprintRef.current) throw new Error(autosaveError || t("error_write"))

        const promise = autosaveMutation.mutateAsync(snapshot)
        autosavePromiseRef.current = promise
        try {
          await promise
        } finally {
          if (autosavePromiseRef.current === promise) autosavePromiseRef.current = null
        }
      })()
      const operation = reviewQueueRef.current
        .catch(() => undefined)
        .then(async () => {
          await reviewFlushPromiseRef.current
          return decision === "accept" ? acceptDesignDocSuggestion(doc.id, id) : rejectDesignDocSuggestion(doc.id, id)
        })
      const queued = operation.then(
        () => undefined,
        () => undefined
      )
      reviewQueueRef.current = queued
      queued.finally(() => {
        if (reviewQueueRef.current === queued) {
          reviewInProgressRef.current = false
          setReviewInProgress(false)
          reviewFlushPromiseRef.current = null
        }
      })
      return operation
    },
    onMutate: (): ReviewScrollSnapshot => {
      setWriteError(null)
      return {
        windowScrollX: window.scrollX,
        windowScrollY: window.scrollY,
        markdownScrollTop: textareaRef.current?.scrollTop ?? markdownScrollTop
      }
    },
    onSuccess: (payload, _variables, scrollSnapshot) => {
      if (!payload.design_doc) return
      canonicalRevisionRef.current = payload.design_doc.canonical_revision
      const nextDraft = payload.design_doc.rendered_markdown
      setDraft(nextDraft)
      setTitle(payload.design_doc.title)
      setSelection(emptySelection())
      setFocusedThreadId(null)
      setFocusedSuggestionId(null)
      if (scrollSnapshot) {
        setMarkdownScrollTop(scrollSnapshot.markdownScrollTop)
        if (textareaRef.current) textareaRef.current.scrollTop = scrollSnapshot.markdownScrollTop
        window.requestAnimationFrame(() => window.scrollTo(scrollSnapshot.windowScrollX, scrollSnapshot.windowScrollY))
      }
      persistedDraftRef.current = persistedDraftFingerprint(payload.design_doc.id, payload.design_doc.title, nextDraft)
      onDocChange(payload.design_doc, payload.message || t("notice_suggestion_reviewed"))
    },
    onError: handleWriteError
  })
  const resolveMutation = useMutation({
    mutationFn: (threadId: number) => resolveDesignDocThread(doc.id, threadId),
    onMutate: () => setWriteError(null),
    onSuccess: (payload) => onDocChange(applyWriteDelta(doc, payload), t("notice_thread_resolved")),
    onError: handleWriteError
  })

  function reviewSuggestion(id: number, decision: "accept" | "reject") {
    const markdown = editorMode === "rich_text" && wysiwygRef.current ? wysiwygHtmlToMarkdown(wysiwygRef.current) : draft
    const snapshot = {
      title,
      markdown,
      fingerprint: persistedDraftFingerprint(doc.id, title, markdown),
      changeMode: effectiveChangeMode
    }
    setDraft(markdown)
    reviewInProgressRef.current = true
    setReviewInProgress(true)
    if (autosaveTimeoutRef.current != null) {
      window.clearTimeout(autosaveTimeoutRef.current)
      autosaveTimeoutRef.current = null
    }
    reviewMutation.mutate({ id, decision, snapshot })
  }
  const highlights = useMemo(() => buildAnchorHighlights(doc), [doc])
  const activeHighlights = useMemo(() => (draft === doc.rendered_markdown ? highlights : []), [doc.rendered_markdown, draft, highlights])
  const historicalVersionForRail = isViewingHistoricalVersion ? (versionThreadsQuery.data ?? null) : null
  const historicalVersionLoadingForRail = isViewingHistoricalVersion && versionThreadsQuery.isPending
  const { entries: railEntries, viewingHistory: railViewingHistory } = useMemo(
    () => activeRailEntries({ doc, historicalVersion: historicalVersionForRail, historicalVersionLoading: historicalVersionLoadingForRail }),
    [doc, historicalVersionForRail, historicalVersionLoadingForRail]
  )
  const [railLayout, setRailLayout] = useState<RailLayout>({ stackShift: 0, margins: {} })

  const selectionCommentsEnabled = canSuggest && !isViewingHistoricalVersion

  const updateSelection = useCallback((event?: ChangeEvent<HTMLTextAreaElement>) => {
    const target = event?.target ?? textareaRef.current
    if (!target) return
    const start = target.selectionStart
    const end = target.selectionEnd
    if (start === end) {
      setSelection({ start, end, text: "", selectedText: "", rect: null })
      return
    }

    const text = target.value.slice(start, end)
    setSelection({ start, end, text, selectedText: text, rect: textareaSelectionRect(target, start, end) })
  }, [])

  const updateWysiwygSelection = useCallback(() => {
    if (!wysiwygRef.current) return

    setSelection(selectionRangeFromRoot(wysiwygRef.current, draft, editorShellRef.current))
  }, [draft])

  // The narrow-view read-only body renders the same markdownToWysiwygHtml
  // output (data-source-start/end spans and all) as the editable Rich Text
  // surface above, just via dangerouslySetInnerHTML instead of
  // contentEditable -- so the same offset-mapping logic applies unchanged,
  // just pointed at a different root.
  const updateReadOnlySelection = useCallback(() => {
    if (!readOnlyBodyRef.current) return

    setSelection(selectionRangeFromRoot(readOnlyBodyRef.current, draft, editorShellRef.current))
  }, [draft])

  const liveSelectionBelongsToActiveSurface = useCallback(() => {
    if (editingLocked) {
      const root = readOnlyBodyRef.current
      const liveSelection = document.getSelection()
      if (!root || !liveSelection || liveSelection.rangeCount === 0) return false

      return selectionRangeBelongsToRoot(root, liveSelection.getRangeAt(0))
    }

    if (editorMode === "markdown") return document.activeElement === textareaRef.current

    const root = wysiwygRef.current
    const liveSelection = document.getSelection()
    if (!root || !liveSelection || liveSelection.rangeCount === 0) return false

    return selectionRangeBelongsToRoot(root, liveSelection.getRangeAt(0))
  }, [editingLocked, editorMode])

  const updateActiveSurfaceSelection = useCallback(() => {
    if (!selectionCommentsEnabled) {
      setSelection(emptySelection())
      return
    }

    if (!liveSelectionBelongsToActiveSurface()) return

    if (editingLocked) {
      updateReadOnlySelection()
      return
    }

    if (editorMode === "markdown") updateSelection()
    else updateWysiwygSelection()
  }, [
    editingLocked,
    editorMode,
    liveSelectionBelongsToActiveSurface,
    selectionCommentsEnabled,
    updateReadOnlySelection,
    updateSelection,
    updateWysiwygSelection
  ])

  const scheduleSelectionRead = useCallback(() => {
    if (selectionReadFrameRef.current != null) window.cancelAnimationFrame(selectionReadFrameRef.current)
    selectionReadFrameRef.current = window.requestAnimationFrame(() => {
      selectionReadFrameRef.current = null
      updateActiveSurfaceSelection()
    })
  }, [updateActiveSurfaceSelection])

  useEffect(() => {
    if (!selectionCommentsEnabled) return

    document.addEventListener("selectionchange", scheduleSelectionRead)
    document.addEventListener("pointerup", scheduleSelectionRead)
    document.addEventListener("touchend", scheduleSelectionRead, { passive: true })
    return () => {
      document.removeEventListener("selectionchange", scheduleSelectionRead)
      document.removeEventListener("pointerup", scheduleSelectionRead)
      document.removeEventListener("touchend", scheduleSelectionRead)
    }
  }, [scheduleSelectionRead, selectionCommentsEnabled])

  useEffect(
    () => () => {
      if (selectionReadFrameRef.current != null) window.cancelAnimationFrame(selectionReadFrameRef.current)
    },
    []
  )

  function openSelectionComposer() {
    setFocusedThreadId(null)
    setFocusedSuggestionId(null)
    if (narrowView) {
      setNarrowDrawerDismissed(false)
      setNarrowDrawerOpen(true)
    }
    window.setTimeout(() => newThreadComposerRef.current?.focus(), 0)
  }

  // Also clears focus, not just visibility: the reopen effect below only
  // fires on a focusedThreadId/focusedSuggestionId *change*, so without
  // this, re-clicking the same already-focused highlighted anchor after
  // dismissing (a no-op state update) would never re-run that effect and
  // the drawer would stay hidden.
  function dismissNarrowDrawer() {
    setNarrowDrawerOpen(false)
    setNarrowDrawerDismissed(true)
    setFocusedThreadId(null)
    setFocusedSuggestionId(null)
  }

  function handleAnchorMarkerClick(event: React.MouseEvent<HTMLElement>) {
    const target = event.target as HTMLElement
    const suggestionMarker = target.closest("[data-suggestion-id]") as HTMLElement | null
    if (suggestionMarker?.dataset.suggestionId) {
      focusSuggestion(Number(suggestionMarker.dataset.suggestionId))
      return
    }
    const marker = target.closest("[data-thread-id]") as HTMLElement | null
    if (marker?.dataset.threadId) focusThread(Number(marker.dataset.threadId))
  }

  function applyFormattingCommand(command: DesignDocFormattingCommand) {
    const activeSelection = selection.end >= selection.start ? selection : { start: 0, end: 0, text: "", selectedText: "", rect: null }
    const options = command === "link" ? { href: window.prompt(t("prompt_link_url"), "https://example.com") || "" } : {}
    const result = applyDesignDocFormattingCommand(draft, activeSelection, command, options)
    if (!result.applied) return

    setDraft(result.markdown)
    setSelection({
      start: result.selection.start,
      end: result.selection.end,
      text: result.markdown.slice(result.selection.start, result.selection.end),
      selectedText: result.markdown.slice(result.selection.start, result.selection.end),
      rect: null
    })
    if (editorMode === "markdown") {
      window.setTimeout(() => {
        textareaRef.current?.focus()
        textareaRef.current?.setSelectionRange(result.selection.start, result.selection.end)
      }, 0)
    } else {
      window.setTimeout(() => {
        if (!wysiwygRef.current) return

        const nextHighlights = result.markdown === doc.rendered_markdown ? activeHighlights : []
        wysiwygRef.current.innerHTML = markdownToWysiwygHtml(result.markdown, nextHighlights, focusedThreadId, focusedSuggestionId)
        wysiwygRef.current.focus()
      }, 0)
    }
  }

  useEffect(() => {
    if (editorMode !== "rich_text" || !wysiwygRef.current) return
    if (document.activeElement === wysiwygRef.current) return

    const nextHtml = markdownToWysiwygHtml(draft, activeHighlights, focusedThreadId, focusedSuggestionId)
    if (wysiwygRef.current.innerHTML !== nextHtml) wysiwygRef.current.innerHTML = nextHtml
    wysiwygRenderRef.current = { highlights: activeHighlights, focusedThreadId, focusedSuggestionId }
  }, [draft, editorMode, focusedThreadId, focusedSuggestionId, activeHighlights, editingLocked])

  // Declared after (and thus, within this component, always flushed after)
  // the Rich Text sync effect above: that effect is what actually inserts
  // the data-thread-id/data-suggestion-id marker elements into the WYSIWYG
  // DOM via innerHTML, and React flushes same-component passive effects in
  // declaration order. Measuring here any earlier -- e.g. from a child
  // component's own effect, or a useLayoutEffect that runs before this one
  // regardless of source order -- would read the previous commit's markers.
  useEffect(() => {
    if (railViewingHistory || railEntries.length === 0) {
      setRailLayout({ stackShift: 0, margins: {} })
      return
    }

    function recomputeNow() {
      // Measure against railContainerRef (the clip wrapper), never against
      // railStackRef itself: railStackRef is the element recomputeNow's own
      // output gets applied to via translateY, so reading its rect would
      // read a mid-transition value while a previous frame's transform is
      // still animating/painting -- a read-modify-write feedback loop that
      // made the rail card jitter between its anchor and the viewport top
      // during fast scroll. The clip wrapper never receives the transform,
      // so its top position is stable across recompute cycles.
      const containerEl = railContainerRef.current
      if (!containerEl) return

      const containerTop = containerEl.getBoundingClientRect().top
      const markerRoot = editorMode === "rich_text" ? wysiwygRef.current : markdownMirrorRef.current
      const measurements = railEntries.map((entry) => {
        const marker = markerRoot?.querySelector(
          entry.kind === "thread" ? `[data-thread-id="${entry.thread.id}"]` : `[data-suggestion-id="${entry.suggestion.id}"]`
        ) as HTMLElement | null
        const anchorStart =
          entry.kind === "thread"
            ? (entry.thread.anchor.last_known_start_offset ?? entry.thread.anchor.start_offset)
            : (entry.suggestion.anchor.last_known_start_offset ?? entry.suggestion.anchor.start_offset)
        const cardEl = entry.kind === "thread" ? threadRefs.current[entry.thread.id] : suggestionRefs.current[entry.suggestion.id]
        return {
          id: entry.id,
          anchorTop: marker ? marker.getBoundingClientRect().top - containerTop : fallbackAnchorTop({ anchorStart, containerTop, draft, markerRoot }),
          height: cardEl?.getBoundingClientRect().height ?? 0
        }
      })

      const pivotId = focusedThreadId != null ? `thread-${focusedThreadId}` : focusedSuggestionId != null ? `suggestion-${focusedSuggestionId}` : null
      setRailLayout(computeRailLayout(measurements, pivotId, RAIL_CARD_GAP))
    }

    function scheduleRecompute() {
      if (railLayoutFrameRef.current != null) return
      railLayoutFrameRef.current = window.requestAnimationFrame(() => {
        railLayoutFrameRef.current = null
        recomputeNow()
      })
    }

    scheduleRecompute()

    const observedElements = [
      railStackRef.current,
      editorMode === "rich_text" ? wysiwygRef.current : markdownMirrorRef.current,
      ...railEntries.map((entry) => (entry.kind === "thread" ? threadRefs.current[entry.thread.id] : suggestionRefs.current[entry.suggestion.id]))
    ].filter((element): element is HTMLDivElement => element != null)

    window.addEventListener("resize", scheduleRecompute)
    window.addEventListener("scroll", scheduleRecompute, true)
    if (typeof ResizeObserver === "undefined") {
      return () => {
        if (railLayoutFrameRef.current != null) window.cancelAnimationFrame(railLayoutFrameRef.current)
        railLayoutFrameRef.current = null
        window.removeEventListener("resize", scheduleRecompute)
        window.removeEventListener("scroll", scheduleRecompute, true)
      }
    }

    const observer = new ResizeObserver(scheduleRecompute)
    observedElements.forEach((element) => observer.observe(element))
    return () => {
      if (railLayoutFrameRef.current != null) window.cancelAnimationFrame(railLayoutFrameRef.current)
      railLayoutFrameRef.current = null
      observer.disconnect()
      window.removeEventListener("resize", scheduleRecompute)
      window.removeEventListener("scroll", scheduleRecompute, true)
    }
  }, [draft, editorMode, focusedSuggestionId, focusedThreadId, railEntries, railViewingHistory])

  useEffect(() => {
    if (!canWriteCanonical) setChangeMode("suggest")
  }, [canWriteCanonical, doc.id])

  useEffect(() => {
    setForceEditable(false)
  }, [doc.id])

  // Anchor clicks and version review both route through focusThread/
  // focusSuggestion regardless of view width; only the narrow-view drawer
  // needs to auto-expand in response, since the desktop rail is always
  // visible in the document flow.
  useEffect(() => {
    if (!narrowView) return
    if (focusedThreadId != null || focusedSuggestionId != null) {
      setNarrowDrawerDismissed(false)
      setNarrowDrawerOpen(true)
    }
  }, [narrowView, focusedThreadId, focusedSuggestionId])

  // Runs one commit after the effect above: threadRefs/suggestionRefs only
  // populate once the drawer's cards actually render, which happens on the
  // render triggered by that effect's setNarrowDrawerOpen(true), not the
  // one where focusedThreadId/focusedSuggestionId first changed. Without
  // this, a focused card deep in a long comment list could open off-screen
  // inside the drawer's own scroll area.
  useEffect(() => {
    if (!narrowView || !narrowDrawerOpen) return

    const cardEl =
      focusedThreadId != null ? threadRefs.current[focusedThreadId] : focusedSuggestionId != null ? suggestionRefs.current[focusedSuggestionId] : null
    cardEl?.scrollIntoView?.({ block: "nearest", behavior: "smooth" })
  }, [narrowView, narrowDrawerOpen, focusedThreadId, focusedSuggestionId])

  useEffect(() => {
    canonicalRevisionRef.current = doc.canonical_revision
  }, [doc.canonical_revision, doc.id])

  useEffect(() => {
    persistedDraftRef.current = persistedDraftFingerprint(doc.id, doc.title, doc.rendered_markdown)
  }, [canWriteCanonical, doc.id])

  useEffect(() => {
    const markdown = versionThreadsQuery.data?.version.markdown
    if (isViewingHistoricalVersion && markdown != null) setDraft(markdown)
  }, [isViewingHistoricalVersion, versionThreadsQuery.data?.version.markdown])

  useEffect(() => {
    const fingerprint = persistedDraftFingerprint(doc.id, title, draft)
    if (!failedAutosaveFingerprintRef.current || fingerprint === failedAutosaveFingerprintRef.current) return

    failedAutosaveFingerprintRef.current = null
    setAutosaveError(null)
  }, [doc.id, draft, title])

  useEffect(() => {
    if (isArchived) return

    const fingerprint = persistedDraftFingerprint(doc.id, title, draft)
    if (fingerprint === persistedDraftRef.current) return
    if (fingerprint === failedAutosaveFingerprintRef.current) return
    if (autosaveMutation.isPending) return

    if (reviewInProgressRef.current) return

    const timeout = window.setTimeout(() => {
      autosaveTimeoutRef.current = null
      if (reviewInProgressRef.current) return
      const snapshot = { title, markdown: draft, fingerprint, changeMode: effectiveChangeMode }
      const promise = autosaveMutation.mutateAsync(snapshot)
      autosavePromiseRef.current = promise
      promise
        .catch(() => undefined)
        .finally(() => {
          if (autosavePromiseRef.current === promise) autosavePromiseRef.current = null
        })
    }, 800)
    autosaveTimeoutRef.current = timeout
    return () => {
      window.clearTimeout(timeout)
      if (autosaveTimeoutRef.current === timeout) autosaveTimeoutRef.current = null
    }
  }, [autosaveMutation.isPending, autosaveMutation.mutateAsync, doc.id, draft, effectiveChangeMode, isArchived, reviewInProgress, title])

  function selectVersion(versionId: string) {
    setVersionsOpen(true)
    setSelectedVersionId(versionId)
    if (versionId === "current") {
      setDraft(doc.rendered_markdown)
      return
    }

    const version = versions.data?.versions.find((candidate) => String(candidate.id) === versionId)
    if (!version) return

    if (version.markdown != null) setDraft(version.markdown)
    setSummary(version.change_summary ?? "")
  }

  const selectedRepositories = repositories.filter((repository) => repoIds.includes(String(repository.id)))

  // focusThread/focusSuggestion only scroll the in-document anchor into
  // view, never the rail card directly. A separate `cardEl.scrollIntoView`
  // used to run here too, but once a card becomes the rail-layout pivot its
  // position is defined to match the anchor's -- a second scroll target
  // computed from the card's pre-recompute position raced the layout
  // effect's own DOM changes (most visibly on the last rail entry, where
  // becoming the pivot can shrink the whole stack's height as it stops
  // absorbing collision push-down from earlier entries), leaving the page
  // scrolled to a stale, sometimes out-of-range position. Scrolling only the
  // anchor sidesteps that: the card catches up for free once the layout
  // effect re-renders with this id as the pivot.
  function focusThread(threadId: number) {
    setFocusedThreadId(threadId)
    setFocusedSuggestionId(null)
    const thread = doc.threads.find((candidate) => candidate.id === threadId)
    const anchor = thread?.anchor
    const start = anchor?.last_known_start_offset ?? anchor?.start_offset
    const end = anchor?.last_known_end_offset ?? anchor?.end_offset
    if (start == null || end == null) return

    if (editorMode === "markdown" && textareaRef.current) {
      textareaRef.current.focus()
      textareaRef.current.setSelectionRange(start, end)
      const nextScrollTop = Math.max(0, Math.floor(start / 80) * 24 - 80)
      textareaRef.current.scrollTop = nextScrollTop
      setMarkdownScrollTop(nextScrollTop)
      return
    }

    const highlightRoot = editingLocked ? readOnlyBodyRef.current : wysiwygRef.current
    const marker = highlightRoot?.querySelector(`[data-thread-id="${threadId}"]`) as HTMLElement | null
    marker?.scrollIntoView?.({ block: "center", behavior: "smooth" })
  }

  function focusSuggestion(suggestionId: number) {
    setFocusedSuggestionId(suggestionId)
    setFocusedThreadId(null)
    const suggestion = doc.suggestions.find((candidate) => candidate.id === suggestionId)
    const anchor = suggestion?.anchor
    const start = anchor?.last_known_start_offset ?? anchor?.start_offset
    const end = anchor?.last_known_end_offset ?? anchor?.end_offset
    if (start == null || end == null) return

    if (editorMode === "markdown" && textareaRef.current) {
      textareaRef.current.focus()
      textareaRef.current.setSelectionRange(start, end)
      const nextScrollTop = Math.max(0, Math.floor(start / 80) * 24 - 80)
      textareaRef.current.scrollTop = nextScrollTop
      setMarkdownScrollTop(nextScrollTop)
      return
    }

    const highlightRoot = editingLocked ? readOnlyBodyRef.current : wysiwygRef.current
    const marker = highlightRoot?.querySelector(`[data-suggestion-id="${suggestionId}"]`) as HTMLElement | null
    marker?.scrollIntoView?.({ block: "center", behavior: "smooth" })
  }

  function focusThreadAtOffset(offset: number) {
    const match = activeHighlights.find((highlight) => offset >= highlight.start && offset <= highlight.end)
    if (match?.threadId) focusThread(match.threadId)
    if (match?.suggestionId) focusSuggestion(match.suggestionId)
  }

  const sectionParams = new URLSearchParams(useLocation().search)
  const linkedOffset = sectionParams.get("section")
  const linkedSection = sectionParams.get("revision") === revision(doc) ? doc.sections?.find((item) => String(item.start_offset) === linkedOffset) : undefined
  useDocumentContext(
    doc,
    {
      draft,
      selection,
      linkedSection: mode === "show" ? linkedSection : undefined,
      busy:
        isViewingHistoricalVersion ||
        reviewInProgress ||
        commentMutation.isPending ||
        replyMutation.isPending ||
        metadataMutation.isPending ||
        resolveMutation.isPending ||
        autosaveMutation.isPending ||
        saveMutation.isPending ||
        persistedDraftRef.current !== persistedDraftFingerprint(doc.id, title, draft),
      refresh(next) {
        canonicalRevisionRef.current = next.canonical_revision
        persistedDraftRef.current = persistedDraftFingerprint(next.id, next.title, next.rendered_markdown)
        setDraft(next.rendered_markdown)
        setTitle(next.title)
        setSelection(emptySelection())
        setFocusedThreadId(null)
        setFocusedSuggestionId(null)
        onDocChange(next)
      }
    },
    focusedThreadId,
    focusedSuggestionId
  )

  const editEntry =
    narrowView && editingLocked ? (
      mode === "chat" ? (
        <Link className={buttonClasses("secondary", "sm")} to={`/design_docs/${doc.id}`}>
          {t("edit")}
        </Link>
      ) : (
        <Button onClick={() => setForceEditable(true)} size="sm">
          {t("edit")}
        </Button>
      )
    ) : null

  return (
    <div className="min-w-0 space-y-4">
      {mode === "show" && linkedOffset !== null ? (
        <Panel tone={linkedSection ? undefined : "error"}>
          {linkedSection ? (
            <section aria-label={linkedSection.text}>
              <Markdown text={sectionText(doc, linkedSection)} />
            </section>
          ) : (
            t("actions.stale")
          )}
        </Panel>
      ) : null}
      <DesignDocTitleBar
        collaborators={collaborators}
        doc={doc}
        editEntry={editEntry}
        narrowView={narrowView}
        repoIds={repoIds}
        repositories={repositories}
        repositoryPickerOpen={repositoryPickerOpen}
        selectedRepositories={selectedRepositories}
        setCollaborators={setCollaborators}
        setRepoIds={setRepoIds}
        setRepositoryPickerOpen={setRepositoryPickerOpen}
        setShareOpen={setShareOpen}
        setTitle={setTitle}
        shareOpen={shareOpen}
        title={title}
        selectedVersionId={selectedVersionId}
        versions={versions.data?.versions ?? []}
        versionsLoading={versions.isPending}
        versionsOpen={versionsOpen}
        onMetadataSave={() =>
          metadataMutation.mutate({
            repository_ids: repoIds.map(Number),
            collaborator_user_ids: collaborators
              .split(",")
              .map((part) => part.trim())
              .filter(Boolean)
              .map(Number)
          })
        }
        onArchive={() => metadataMutation.mutate({ state: "archived" })}
        onUnarchive={() => metadataMutation.mutate({ state: "draft" })}
        onSave={() => {
          if (effectiveChangeMode === "edit" && !summaryVisible) {
            setSummaryVisible(true)
            return
          }

          saveMutation.mutate()
        }}
        saveLabel={saveLabel}
        saveDisabled={saveDisabled || isArchived}
        archiveDisabled={metadataMutation.isPending}
        canArchive={canArchive}
        canUnarchive={canUnarchive}
        canManageMetadata={canWriteCanonical}
        isArchived={isArchived}
        onVersionChange={selectVersion}
        onVersionsOpen={() => setVersionsOpen(true)}
        onVisibilityChange={(visibility) => metadataMutation.mutate({ visibility })}
      />
      {writeError ? (
        <Notice tone="danger">
          <div role="alert">{writeError}</div>
        </Notice>
      ) : null}
      {autosaveError ? (
        <Notice tone="danger">
          <div role="alert">{autosaveError}</div>
        </Notice>
      ) : null}
      {isArchived ? (
        <Notice>
          <div className="flex flex-wrap items-center gap-2">
            <StatusLabel value="archived" />
            <Text tone="default">{t("archived_read_only")}</Text>
          </div>
        </Notice>
      ) : null}
      <div className={`grid min-w-0 gap-4 ${mode === "chat" ? "" : "xl:grid-cols-[minmax(0,1fr)_22rem]"}`}>
        <section className={`min-w-0 space-y-4 ${narrowView && !compact && !narrowDrawerDismissed ? "pb-14" : ""}`}>
          <Section.Root className="overflow-visible p-0">
            {summaryVisible ? (
              <div className="flex flex-wrap items-center justify-between gap-3 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
                {summaryVisible ? (
                  <Input
                    aria-label={t("aria_change_summary")}
                    className="min-w-[12rem] flex-1"
                    placeholder={t("optional_change_summary")}
                    value={summary}
                    onChange={(event) => setSummary(event.target.value)}
                  />
                ) : null}
              </div>
            ) : null}
            {editingLocked ? (
              <div className="relative" ref={editorShellRef}>
                <DesignDocReadOnlyBody
                  bodyRef={readOnlyBodyRef}
                  draft={draft}
                  focusedSuggestionId={focusedSuggestionId}
                  focusedThreadId={focusedThreadId}
                  highlights={activeHighlights}
                  onClick={handleAnchorMarkerClick}
                  onKeyUp={updateReadOnlySelection}
                  onMouseUp={updateReadOnlySelection}
                  onPointerUp={scheduleSelectionRead}
                  onTouchEnd={scheduleSelectionRead}
                />
                <SelectionCommentAffordance
                  disabled={selection.end <= selection.start || !selectionCommentsEnabled}
                  selection={selection}
                  onOpenComposer={openSelectionComposer}
                />
              </div>
            ) : (
              <>
                <DesignDocFormattingToolbar
                  canWriteCanonical={canWriteCanonical}
                  readOnly={isArchived || !canSuggest}
                  changeMode={effectiveChangeMode}
                  draft={draft}
                  editorMode={editorMode}
                  selection={selection}
                  setChangeMode={setChangeMode}
                  setEditorMode={setEditorMode}
                  onCommand={applyFormattingCommand}
                />
                <div className="relative" ref={editorShellRef}>
                  {editorMode === "markdown" ? (
                    <label className="relative flex min-h-[36rem] flex-col overflow-hidden">
                      <span className="sr-only">{t("markdown_editor")}</span>
                      <MarkdownHighlightMirror
                        draft={draft}
                        focusedSuggestionId={focusedSuggestionId}
                        focusedThreadId={focusedThreadId}
                        highlights={activeHighlights}
                        mirrorRef={markdownMirrorRef}
                        scrollTop={markdownScrollTop}
                      />
                      <textarea
                        aria-label={t("markdown_editor")}
                        className="relative z-10 min-h-[36rem] flex-1 resize-y bg-transparent p-4 font-mono text-sm leading-6 text-transparent caret-gray-900 outline-none selection:bg-brand/20 dark:caret-gray-100"
                        onBlur={() => updateSelection()}
                        onClick={(event) => focusThreadAtOffset(event.currentTarget.selectionStart)}
                        onChange={(event) => setDraft(event.target.value)}
                        onKeyUp={() => updateSelection()}
                        onMouseUp={() => updateSelection()}
                        onPointerUp={scheduleSelectionRead}
                        onScroll={(event) => setMarkdownScrollTop(event.currentTarget.scrollTop)}
                        onTouchEnd={scheduleSelectionRead}
                        readOnly={isArchived}
                        ref={textareaRef}
                        value={draft}
                      />
                    </label>
                  ) : (
                    <div
                      aria-label={t("rich_text_editor")}
                      className="chat-prose min-h-[36rem] max-w-none p-4 text-sm leading-6 text-gray-900 outline-none focus:ring-2 focus:ring-brand dark:text-gray-100"
                      contentEditable={!isArchived}
                      onBlur={() => {
                        setDraft(wysiwygHtmlToMarkdown(wysiwygRef.current))
                        window.setTimeout(() => {
                          if (document.activeElement === newThreadComposerRef.current) return
                          updateWysiwygSelection()
                        }, 0)
                      }}
                      onClick={handleAnchorMarkerClick}
                      onInput={() => {
                        if (!wysiwygRef.current) return
                        const markdown = wysiwygHtmlToMarkdown(wysiwygRef.current)
                        const rendered = wysiwygRenderRef.current
                        resyncWysiwygSourceOffsets(wysiwygRef.current, markdown, rendered.highlights, rendered.focusedThreadId, rendered.focusedSuggestionId)
                        setDraft(markdown)
                      }}
                      onKeyUp={updateWysiwygSelection}
                      onMouseUp={updateWysiwygSelection}
                      onPointerUp={scheduleSelectionRead}
                      onTouchEnd={scheduleSelectionRead}
                      ref={wysiwygRef}
                      role="textbox"
                      suppressContentEditableWarning
                      tabIndex={0}
                    />
                  )}
                  <SelectionCommentAffordance
                    disabled={selection.end <= selection.start || !selectionCommentsEnabled}
                    selection={selection}
                    onOpenComposer={openSelectionComposer}
                  />
                </div>
              </>
            )}
          </Section.Root>
        </section>
        <aside className="space-y-4">
          <ThreadPanel
            commentPending={commentMutation.isPending}
            compact={compact}
            composerRef={newThreadComposerRef}
            doc={doc}
            drawerDismissed={narrowDrawerDismissed}
            drawerOpen={narrowDrawerOpen}
            historicalVersion={historicalVersionForRail}
            historicalVersionLoading={historicalVersionLoadingForRail}
            focusedThreadId={focusedThreadId}
            focusedSuggestionId={focusedSuggestionId}
            narrowView={narrowView}
            readOnly={isArchived}
            canComment={canSuggest}
            canReviewSuggestions={canReviewSuggestions}
            railEntries={railEntries}
            railLayout={railLayout}
            railContainerRef={railContainerRef}
            railStackRef={railStackRef}
            replyBodies={replyBodies}
            replyPending={replyMutation.isPending}
            selection={selection}
            suggestionRefs={suggestionRefs}
            threadRefs={threadRefs}
            onDismissDrawer={dismissNarrowDrawer}
            onDrawerOpenChange={setNarrowDrawerOpen}
            onFocus={focusThread}
            onFocusSuggestion={focusSuggestion}
            onComment={(body, onSuccess) => commentMutation.mutate(body, { onSuccess })}
            onReply={(threadId) => {
              const body = replyBodies[threadId]?.trim()
              if (!body || replyPendingRef.current) return

              replyPendingRef.current = true
              replyMutation.mutate(
                { threadId, body },
                {
                  onSettled: () => {
                    replyPendingRef.current = false
                  }
                }
              )
            }}
            onReplyChange={(threadId, body) => setReplyBodies((current) => ({ ...current, [threadId]: body }))}
            onResolve={(threadId) => resolveMutation.mutate(threadId)}
            onReview={reviewSuggestion}
          />
        </aside>
      </div>
    </div>
  )
}

function DesignDocTitleBar({
  archiveDisabled,
  canArchive,
  canUnarchive,
  collaborators,
  doc,
  editEntry,
  narrowView,
  repoIds,
  repositories,
  repositoryPickerOpen,
  selectedRepositories,
  selectedVersionId,
  setCollaborators,
  setRepoIds,
  setRepositoryPickerOpen,
  setShareOpen,
  setTitle,
  shareOpen,
  title,
  versions,
  versionsLoading,
  versionsOpen,
  canManageMetadata,
  isArchived,
  onArchive,
  onMetadataSave,
  onSave,
  saveLabel,
  saveDisabled,
  onUnarchive,
  onVersionChange,
  onVersionsOpen,
  onVisibilityChange
}: {
  archiveDisabled: boolean
  canArchive: boolean
  canUnarchive: boolean
  collaborators: string
  canManageMetadata: boolean
  doc: DesignDocDetail
  editEntry: ReactNode
  isArchived: boolean
  narrowView: boolean
  repoIds: string[]
  repositories: Array<{ id: number; slug: string }>
  repositoryPickerOpen: boolean
  selectedRepositories: Array<{ id: number; slug: string }>
  selectedVersionId: string
  setCollaborators: (value: string) => void
  setRepoIds: (value: string[]) => void
  setRepositoryPickerOpen: (value: boolean) => void
  setShareOpen: (value: boolean) => void
  setTitle: (value: string) => void
  shareOpen: boolean
  title: string
  versions: DesignDocVersion[]
  versionsLoading: boolean
  versionsOpen: boolean
  onArchive: () => void
  onMetadataSave: () => void
  onSave: () => void
  onUnarchive: () => void
  saveLabel: string
  saveDisabled: boolean
  onVersionChange: (versionId: string) => void
  onVersionsOpen: () => void
  onVisibilityChange: (visibility: "private" | "public") => void
}) {
  const { t } = useT("design_docs")
  const titleBarRef = useRef<HTMLElement | null>(null)
  const shareButtonRef = useRef<HTMLButtonElement | null>(null)
  const [shareMenuStyle, setShareMenuStyle] = useState<React.CSSProperties>({})
  const [moreOpen, setMoreOpen] = useState(false)
  const moreMenuRef = useDismissiblePopup<HTMLDivElement>(moreOpen, () => setMoreOpen(false))

  function positionShareMenu() {
    const rect = shareButtonRef.current?.getBoundingClientRect()
    const containerRect = shareButtonRef.current?.parentElement?.getBoundingClientRect()
    if (!rect || !containerRect) {
      setShareMenuStyle({})
      return
    }

    const edgePadding = 16
    const menuWidth = Math.min(320, Math.max(0, window.innerWidth - edgePadding * 2))
    const boundary = titleBarRef.current?.getBoundingClientRect()
    const viewportBoundaryLeft = edgePadding
    const viewportBoundaryRight = window.innerWidth - edgePadding
    const clampedBoundaryLeft = Math.max(boundary?.left ?? viewportBoundaryLeft, viewportBoundaryLeft)
    const clampedBoundaryRight = Math.min(boundary?.right ?? viewportBoundaryRight, viewportBoundaryRight)
    const boundaryLeft = clampedBoundaryLeft < clampedBoundaryRight ? clampedBoundaryLeft : viewportBoundaryLeft
    const boundaryRight = clampedBoundaryLeft < clampedBoundaryRight ? clampedBoundaryRight : viewportBoundaryRight
    const minLeft = boundaryLeft
    const maxLeft = Math.max(minLeft, boundaryRight - menuWidth)
    const viewportLeft = Math.min(Math.max(rect.left, minLeft), maxLeft)

    setShareMenuStyle({
      left: `${Math.round(viewportLeft - containerRect.left)}px`,
      width: `${Math.round(menuWidth)}px`
    })
  }

  function toggleShareMenu() {
    const nextOpen = !shareOpen
    if (nextOpen) positionShareMenu()
    setShareOpen(nextOpen)
  }

  const repositoryPicker = (
    <div className="relative min-w-0">
      <div className="flex max-w-full flex-wrap items-center gap-1.5">
        {selectedRepositories.length === 0 ? (
          <Text as="span" variant="caption" tone="muted">
            {t("no_repositories")}
          </Text>
        ) : null}
        {selectedRepositories.map((repository) => (
          <span className="max-w-[11rem] truncate rounded border border-border px-2 py-1 text-xs text-text-secondary" key={repository.id}>
            {repository.slug}
          </span>
        ))}
        {canManageMetadata ? (
          <Button
            aria-expanded={repositoryPickerOpen}
            aria-label={t("aria_add_repository")}
            className="h-7 w-7"
            onClick={() => setRepositoryPickerOpen(!repositoryPickerOpen)}
            size="icon"
            variant="secondary"
          >
            <span aria-hidden="true" className="text-base leading-none">
              +
            </span>
          </Button>
        ) : null}
      </div>
      {repositoryPickerOpen && canManageMetadata ? (
        <div className="absolute left-0 z-20 mt-2 w-72 rounded border border-border bg-surface p-3 shadow-lg">
          <label className="block text-xs font-medium uppercase text-text-muted">
            {t("repositories")}
            <Select
              aria-label={t("aria_repository_associations")}
              className="mt-1 min-h-24"
              multiple
              value={repoIds}
              onChange={(event) => setRepoIds(Array.from(event.target.selectedOptions).map((option) => option.value))}
            >
              {repositories.map((repository) => (
                <option key={repository.id} value={repository.id}>
                  {repository.slug}
                </option>
              ))}
            </Select>
          </label>
          <div className="mt-3 flex justify-end">
            <Button onClick={onMetadataSave} size="sm" variant="secondary">
              {t("save_repositories")}
            </Button>
          </div>
        </div>
      ) : null}
    </div>
  )

  const shareControl = (
    <div className="relative">
      {canManageMetadata ? (
        <Button aria-expanded={shareOpen} onClick={toggleShareMenu} ref={shareButtonRef} size="sm" variant="secondary">
          {t("share")}
        </Button>
      ) : (
        <StatusLabel value="review only" />
      )}
      {shareOpen && canManageMetadata ? (
        <div
          className="absolute z-40 mt-2 max-w-[calc(100vw-2rem)] rounded border border-gray-200 bg-white p-3 shadow-lg dark:border-gray-700 dark:bg-gray-950"
          data-testid="design-doc-share-menu"
          style={shareMenuStyle}
        >
          <label className="block text-xs font-medium uppercase text-gray-500 dark:text-gray-400">
            {t("visibility")}
            <Select
              aria-label={t("aria_share_visibility")}
              className="mt-1"
              value={doc.visibility}
              onChange={(event) => onVisibilityChange(event.target.value as "private" | "public")}
            >
              <option value="private">{t("visibility_private")}</option>
              <option value="public">{t("visibility_public")}</option>
            </Select>
          </label>
          <label className="mt-3 block text-xs font-medium uppercase text-gray-500 dark:text-gray-400">
            {t("explicit_collaborators")}
            <Input
              aria-label={t("aria_collaborator_user_ids")}
              className="mt-1"
              value={collaborators}
              onChange={(event) => setCollaborators(event.target.value)}
            />
          </label>
          <Text className="mt-3" variant="caption" tone="muted">
            {t("owner", { name: doc.owner?.name || doc.owner?.email_address || t("unknown_owner") })}
          </Text>
          <div className="mt-3 flex justify-end">
            <Button onClick={onMetadataSave} size="sm" variant="secondary">
              {t("save_sharing")}
            </Button>
          </div>
        </div>
      ) : null}
    </div>
  )

  const versionSelector = (
    <Select
      aria-label={t("aria_version_selection")}
      className={narrowView ? "w-full" : "ml-auto max-w-[12rem]"}
      fullWidth={false}
      onFocus={onVersionsOpen}
      onMouseDown={onVersionsOpen}
      value={selectedVersionId}
      onChange={(event) => onVersionChange(event.target.value)}
    >
      <option value="current">{t("version_current", { number: doc.current_version_number ?? "?" })}</option>
      {versionsOpen && versionsLoading ? <option value="loading">{t("loading")}</option> : null}
      {versions.map((version) => (
        <option key={version.id} value={version.id}>
          v{version.version_number}
          {version.change_summary ? ` - ${version.change_summary}` : ""}
        </option>
      ))}
    </Select>
  )

  const archiveControl = canArchive ? (
    <Button disabled={archiveDisabled} onClick={onArchive} size="sm" variant="secondary">
      {t("archive")}
    </Button>
  ) : canUnarchive ? (
    <Button disabled={archiveDisabled} onClick={onUnarchive} size="sm" variant="secondary">
      {t("unarchive")}
    </Button>
  ) : null

  if (narrowView) {
    return (
      <section
        aria-label={t("aria_title_bar")}
        className="rounded-[var(--radius-panel)] border border-[length:var(--border-width)] border-border bg-surface p-3 text-text-primary"
        ref={titleBarRef}
      >
        <div className="flex items-center gap-2">
          <div className="min-w-0 flex-1">
            <Text className="truncate" variant="heading-sm">
              {title}
            </Text>
            <PluginBacklinks type="doc" id={doc.id} />
            <Text className="mt-1 flex items-center gap-1" variant="caption" tone="muted">
              <CopyableSlug className="text-xs font-medium" slug={doc.display_id} />
              <span>
                {t("saved_prefix")} <RelativeTimestamp value={doc.updated_at} />
              </span>
            </Text>
          </div>
          {editEntry}
          <div className="relative shrink-0" ref={moreMenuRef}>
            <Button
              aria-expanded={moreOpen}
              aria-label={t("aria_title_bar_more_actions")}
              className="h-8 w-8"
              onClick={() => setMoreOpen((open) => !open)}
              size="icon"
              variant="secondary"
            >
              <span aria-hidden="true" className="text-base leading-none">
                ...
              </span>
            </Button>
            {moreOpen ? (
              <div
                className="absolute right-0 z-40 mt-2 w-72 max-w-[calc(100vw-2rem)] space-y-3 rounded border border-border bg-surface p-3 shadow-lg"
                data-testid="design-doc-title-bar-menu"
                role="menu"
              >
                <div className="flex flex-wrap items-center gap-2">
                  <StatusLabel value={doc.visibility} />
                  <StatusLabel value={doc.state} />
                </div>
                {repositoryPicker}
                <div className="flex flex-wrap items-center gap-2">
                  {shareControl}
                  {archiveControl}
                  {!isArchived ? (
                    <Button disabled={saveDisabled} onClick={onSave} size="sm">
                      {saveLabel}
                    </Button>
                  ) : null}
                </div>
                {versionSelector}
              </div>
            ) : null}
          </div>
        </div>
      </section>
    )
  }

  return (
    <section
      aria-label={t("aria_title_bar")}
      className="rounded-[var(--radius-panel)] border border-[length:var(--border-width)] border-border bg-surface p-3 text-text-primary"
      ref={titleBarRef}
    >
      <div className="flex flex-wrap items-center gap-3">
        <div className="min-w-[14rem] flex-1">
          <PluginBacklinks type="doc" id={doc.id} />
          <Input aria-label={t("aria_title_input")} disabled={!canManageMetadata} value={title} onChange={(event) => setTitle(event.target.value)} />
          <Text className="mt-1 flex items-center gap-1" variant="caption" tone="muted">
            <CopyableSlug className="text-xs font-medium" slug={doc.display_id} />
            <span>
              {t("saved_prefix")} <RelativeTimestamp value={doc.updated_at} />
            </span>
          </Text>
        </div>
        <StatusLabel value={doc.visibility} />
        <StatusLabel value={doc.state} />
        {repositoryPicker}
        {shareControl}
        {archiveControl}
        {!isArchived ? (
          <Button disabled={saveDisabled} onClick={onSave} size="sm">
            {saveLabel}
          </Button>
        ) : null}
        {versionSelector}
      </div>
    </section>
  )
}

function MarkdownHighlightMirror({
  draft,
  focusedSuggestionId,
  focusedThreadId,
  highlights,
  mirrorRef,
  scrollTop
}: {
  draft: string
  focusedSuggestionId: number | null
  focusedThreadId: number | null
  highlights: AnchorHighlight[]
  mirrorRef?: React.MutableRefObject<HTMLDivElement | null>
  scrollTop: number
}) {
  return (
    <div
      aria-hidden="true"
      className="pointer-events-none absolute inset-0 z-0 min-h-[36rem] whitespace-pre-wrap break-words p-4 font-mono text-sm leading-6 text-gray-900 dark:text-gray-100"
      data-testid="markdown-highlight-mirror"
      ref={mirrorRef}
      style={{ transform: scrollTop > 0 ? `translateY(-${scrollTop}px)` : undefined }}
    >
      {highlightTextSegments(draft, highlights).map((segment, index) => {
        if (!segment.highlight) return <span key={index}>{segment.text}</span>

        const focused = segment.highlight.threadId === focusedThreadId || segment.highlight.suggestionId === focusedSuggestionId
        if (segment.highlight.kind === "suggestion") {
          if (segment.highlight.renderMode === "block") {
            return (
              <mark
                className={`rounded-sm px-0.5 ${focused ? "bg-amber-300/70 ring-1 ring-amber-500 dark:bg-amber-500/50" : "bg-amber-100 text-amber-950 dark:bg-amber-900/40 dark:text-amber-100"}`}
                data-anchor-status={segment.highlight.status}
                data-block-suggestion-state={segment.highlight.suggestionState}
                data-suggestion-id={segment.highlight.suggestionId}
                key={index}
              >
                {segment.text}
              </mark>
            )
          }

          const diff = inlineSuggestionDiff(segment.highlight.originalMarkdown ?? segment.text, segment.highlight.proposedMarkdown || "")
          return (
            <span
              className={`rounded-sm px-0.5 ${focused ? "bg-amber-300/70 ring-1 ring-amber-500 dark:bg-amber-500/50" : "bg-surface-raised"}`}
              data-anchor-status={segment.highlight.status}
              data-inline-suggestion-state={segment.highlight.suggestionState}
              data-suggestion-id={segment.highlight.suggestionId}
              key={index}
            >
              <MarkdownSuggestionDiff diff={diff} sourceText={segment.text} />
            </span>
          )
        }

        return (
          <mark
            className={`rounded-sm px-0.5 ${focused ? "bg-amber-300/70 ring-1 ring-amber-500 dark:bg-amber-500/50" : "bg-yellow-200/70 dark:bg-yellow-500/30"}`}
            data-anchor-status={segment.highlight.status}
            data-thread-id={segment.highlight.threadId}
            key={index}
          >
            {segment.text}
          </mark>
        )
      })}
    </div>
  )
}

function DesignDocFormattingToolbar({
  canWriteCanonical,
  changeMode,
  draft,
  editorMode,
  readOnly,
  selection,
  setChangeMode,
  setEditorMode,
  onCommand
}: {
  canWriteCanonical: boolean
  changeMode: ChangeMode
  draft: string
  editorMode: EditorMode
  readOnly: boolean
  selection: SelectionRange
  setChangeMode: (mode: ChangeMode) => void
  setEditorMode: (mode: EditorMode) => void
  onCommand: (command: DesignDocFormattingCommand) => void
}) {
  const { t } = useT("design_docs")
  const wideToolbar = useMediaQuery("(min-width: 768px)", true)
  const [moreOpen, setMoreOpen] = useState(false)
  const moreMenuRef = useDismissiblePopup<HTMLDivElement>(moreOpen, () => setMoreOpen(false))
  const range = selection.end >= selection.start ? selection : { start: 0, end: 0 }
  const blockOptions: Array<{ command: ToolbarBlockCommand; label: string }> = [
    { command: "paragraph", label: t("toolbar.paragraph") },
    { command: "heading_1", label: "H1" },
    { command: "heading_2", label: "H2" },
    { command: "heading_3", label: "H3" },
    { command: "heading_4", label: "H4" },
    { command: "blockquote", label: t("toolbar.quote") },
    { command: "fenced_code", label: t("toolbar.code_block") }
  ]
  const inlineItems: Array<{ command: DesignDocFormattingCommand; icon: string; label: string; className?: string }> = [
    { command: "bold", icon: "B", label: t("toolbar.bold"), className: "font-black" },
    { command: "italic", icon: "I", label: t("toolbar.italic"), className: "font-serif italic" },
    { command: "inline_code", icon: "`", label: t("toolbar.inline_code"), className: "font-mono" },
    { command: "link", icon: "[]", label: t("toolbar.link") },
    { command: "strikethrough", icon: "S", label: t("toolbar.strikethrough"), className: "line-through" }
  ]
  const listItems: Array<{ command: DesignDocFormattingCommand; icon: string; label: string }> = [
    { command: "unordered_list", icon: "-.", label: t("toolbar.bulleted_list") },
    { command: "ordered_list", icon: "1.", label: t("toolbar.numbered_list") }
  ]
  const moreItems: Array<{ command: DesignDocFormattingCommand; label: string }> = [
    { command: "table", label: t("toolbar.table") },
    { command: "horizontal_rule", label: t("toolbar.divider") },
    { command: "nested_list", label: t("toolbar.indent_list_item") }
  ]
  const selectedBlock = currentBlockCommand(draft, range)

  function commandDisabled(command: DesignDocFormattingCommand) {
    return readOnly || !canApplyDesignDocFormattingCommand(draft, range, command)
  }

  function runCommand(command: DesignDocFormattingCommand) {
    if (commandDisabled(command)) return
    setMoreOpen(false)
    onCommand(command)
  }

  return (
    <div
      aria-label={t("aria_formatting_toolbar")}
      className="sticky top-0 z-20 flex min-w-0 items-center gap-2 rounded-t border-b border-gray-200 bg-gray-50 px-3 py-2 max-lg:top-14 dark:border-gray-700 dark:bg-gray-950/40"
      data-testid="design-doc-formatting-toolbar"
      role="toolbar"
    >
      <div className="flex min-w-0 flex-1 items-center gap-2 overflow-x-auto" data-testid="design-doc-formatting-toolbar-scroll">
        <div aria-label={t("aria_editor_mode")} className="inline-flex shrink-0 overflow-hidden rounded border border-border bg-surface text-sm" role="tablist">
          {(["rich_text", "markdown"] as EditorMode[]).map((candidate) => (
            <button
              aria-selected={editorMode === candidate}
              className={`px-3 py-1.5 font-medium capitalize ${editorMode === candidate ? "bg-brand text-on-brand" : "text-text-secondary hover:bg-surface-raised"}`}
              key={candidate}
              onClick={() => setEditorMode(candidate)}
              role="tab"
              type="button"
            >
              {candidate === "markdown" ? t("editor_mode.markdown") : t("editor_mode.rich_text")}
            </button>
          ))}
        </div>

        <div aria-label={t("aria_change_mode")} className="inline-flex shrink-0 overflow-hidden rounded border border-border bg-surface text-sm" role="group">
          {readOnly ? (
            <span className="px-3 py-1.5 text-sm font-medium text-text-secondary">{t("read_only")}</span>
          ) : canWriteCanonical ? (
            (["edit", "suggest"] as ChangeMode[]).map((candidate) => (
              <button
                aria-pressed={changeMode === candidate}
                className={`px-3 py-1.5 font-medium capitalize ${changeMode === candidate ? "bg-brand text-on-brand" : "text-text-secondary hover:bg-surface-raised"}`}
                key={candidate}
                onClick={() => setChangeMode(candidate)}
                type="button"
              >
                {candidate === "edit" ? t("edit") : t("suggest")}
              </button>
            ))
          ) : (
            <span className="px-3 py-1.5 text-sm font-medium text-text-secondary">{t("suggest")}</span>
          )}
        </div>

        <Select
          aria-label={t("aria_block_type")}
          className="h-8 min-w-[8.5rem] shrink-0 py-1 text-xs"
          fullWidth={false}
          value={selectedBlock}
          onChange={(event) => runCommand(event.target.value as ToolbarBlockCommand)}
        >
          {blockOptions.map((option) => (
            <option disabled={commandDisabled(option.command)} key={option.command} value={option.command}>
              {option.label}
            </option>
          ))}
        </Select>

        <ToolbarButtonGroup label={t("aria_inline_formatting")}>
          {inlineItems.map((item) => (
            <ToolbarIconButton
              disabled={commandDisabled(item.command)}
              icon={item.icon}
              iconClassName={item.className}
              key={item.command}
              label={item.label}
              onClick={() => runCommand(item.command)}
            />
          ))}
        </ToolbarButtonGroup>

        {wideToolbar ? (
          <ToolbarButtonGroup label={t("aria_list_formatting")}>
            {listItems.map((item) => (
              <ToolbarIconButton
                disabled={commandDisabled(item.command)}
                icon={item.icon}
                key={item.command}
                label={item.label}
                onClick={() => runCommand(item.command)}
              />
            ))}
          </ToolbarButtonGroup>
        ) : null}
      </div>

      <div className="relative shrink-0" ref={moreMenuRef}>
        <ToolbarIconButton
          ariaExpanded={moreOpen}
          disabled={readOnly}
          icon="..."
          label={t("toolbar.more_formatting")}
          onClick={() => setMoreOpen((open) => !open)}
        />
        {moreOpen ? (
          <div
            className="absolute right-0 z-20 mt-2 w-56 rounded border border-gray-200 bg-white py-1 shadow-lg dark:border-gray-700 dark:bg-gray-900"
            role="menu"
          >
            {!wideToolbar
              ? listItems.map((item) => (
                  <button
                    className="block w-full px-3 py-2 text-left text-sm text-text-primary hover:bg-surface-raised disabled:cursor-not-allowed disabled:opacity-50"
                    disabled={commandDisabled(item.command)}
                    key={item.command}
                    onClick={() => runCommand(item.command)}
                    role="menuitem"
                    type="button"
                  >
                    {item.label}
                  </button>
                ))
              : null}
            {moreItems.map((item) => (
              <button
                className="block w-full px-3 py-2 text-left text-sm text-text-primary hover:bg-surface-raised disabled:cursor-not-allowed disabled:opacity-50"
                disabled={commandDisabled(item.command)}
                key={item.command}
                onClick={() => runCommand(item.command)}
                role="menuitem"
                type="button"
              >
                {item.label}
              </button>
            ))}
            <button
              className="block w-full border-t border-border px-3 py-2 text-left text-sm text-text-secondary disabled:cursor-not-allowed disabled:opacity-50"
              disabled
              role="menuitem"
              type="button"
            >
              {t("toolbar.table_row_actions")}
            </button>
            <button
              className="block w-full px-3 py-2 text-left text-sm text-text-secondary disabled:cursor-not-allowed disabled:opacity-50"
              disabled
              role="menuitem"
              type="button"
            >
              {t("toolbar.table_column_actions")}
            </button>
          </div>
        ) : null}
      </div>
    </div>
  )
}

// Narrow-view (compact chat tabs, or a mobile-width repository/index route)
// stand-in for the formatting toolbar + editable textarea/contentEditable
// surfaces: plain rendered content, instead of the always-live editing
// toolbar there isn't room for at this width. The Edit affordance back into
// the full editor lives in the collapsed DesignDocTitleBar, not here. Reuses
// markdownToWysiwygHtml -- the same renderer the editable Rich Text surface
// uses -- so active thread/suggestion anchors still highlight and carry
// data-thread-id/data-suggestion-id markers a click can resolve back to the
// bottom comment drawer (DesignDocEditor's handleAnchorMarkerClick).
function DesignDocReadOnlyBody({
  bodyRef,
  draft,
  focusedSuggestionId,
  focusedThreadId,
  highlights,
  onClick,
  onKeyUp,
  onMouseUp,
  onPointerUp,
  onTouchEnd
}: {
  bodyRef: React.MutableRefObject<HTMLDivElement | null>
  draft: string
  focusedSuggestionId: number | null
  focusedThreadId: number | null
  highlights: AnchorHighlight[]
  onClick: (event: React.MouseEvent<HTMLElement>) => void
  onKeyUp: () => void
  onMouseUp: () => void
  onPointerUp: () => void
  onTouchEnd: () => void
}) {
  const { t } = useT("design_docs")

  return (
    <div className="p-4" data-testid="design-doc-read-only-body">
      <section
        aria-label={t("document_content")}
        className="chat-prose min-h-[36rem] max-w-none text-sm leading-6 text-text-primary"
        dangerouslySetInnerHTML={{ __html: markdownToWysiwygHtml(draft, highlights, focusedThreadId, focusedSuggestionId) }}
        onClick={onClick}
        onKeyUp={onKeyUp}
        onMouseUp={onMouseUp}
        onPointerUp={onPointerUp}
        onTouchEnd={onTouchEnd}
        ref={bodyRef}
        tabIndex={0}
      />
    </div>
  )
}

function ToolbarButtonGroup({ children, label }: { children: ReactNode; label: string }) {
  return (
    <div aria-label={label} className="inline-flex shrink-0 overflow-hidden rounded border border-border bg-surface" role="group">
      {children}
    </div>
  )
}

function ToolbarIconButton({
  ariaExpanded,
  disabled = false,
  icon,
  iconClassName = "",
  label,
  onClick
}: {
  ariaExpanded?: boolean
  disabled?: boolean
  icon: string
  iconClassName?: string
  label: string
  onClick: () => void
}) {
  return (
    <button
      aria-expanded={ariaExpanded}
      aria-label={label}
      className="flex h-8 w-8 items-center justify-center border-r border-border text-xs font-semibold text-text-secondary last:border-r-0 hover:bg-surface-raised hover:text-text-primary focus:outline-none focus-visible:ring-2 focus-visible:ring-brand disabled:cursor-not-allowed disabled:opacity-50"
      disabled={disabled}
      onClick={onClick}
      onMouseDown={(event) => event.preventDefault()}
      title={label}
      type="button"
    >
      <span aria-hidden="true" className={iconClassName}>
        {icon}
      </span>
    </button>
  )
}

function currentBlockCommand(markdown: string, selection: DesignDocFormattingSelection): ToolbarBlockCommand {
  const start = Math.max(0, Math.min(markdown.length, selection.start))
  const lineStart = markdown.lastIndexOf("\n", Math.max(0, start - 1)) + 1
  const lineEnd = markdown.indexOf("\n", start)
  const line = markdown.slice(lineStart, lineEnd === -1 ? markdown.length : lineEnd)
  const heading = line.match(/^\s{0,3}(#{1,4})\s+/)
  if (heading) return `heading_${heading[1].length}` as ToolbarBlockCommand
  if (/^\s{0,3}>\s?/.test(line)) return "blockquote"
  if (/^\s*```/.test(line)) return "fenced_code"
  return "paragraph"
}

function SelectionCommentAffordance({ disabled, selection, onOpenComposer }: { disabled: boolean; selection: SelectionRange; onOpenComposer: () => void }) {
  const { t } = useT("design_docs")

  if (disabled) return null

  return (
    <div className="absolute z-30" style={selection.rect ? selectionAffordanceStyle(selection.rect) : { left: "1rem", top: "1rem" }}>
      <Button
        aria-label={t("aria_comment_on_selection")}
        className="h-9 w-9 rounded-full shadow-lg"
        onClick={onOpenComposer}
        onMouseDown={(event) => event.preventDefault()}
        size="icon"
        title={t("aria_comment_on_selection")}
        variant="secondary"
      >
        <CommentIcon />
      </Button>
    </div>
  )
}

function activeRailEntries({
  doc,
  historicalVersion,
  historicalVersionLoading
}: {
  doc: DesignDocDetail
  historicalVersion: { version: DesignDocVersion; threads: DesignDocThread[]; suggestions: DesignDocSuggestion[] } | null
  historicalVersionLoading: boolean
}) {
  const viewingHistory = historicalVersionLoading || historicalVersion != null
  // While a historical version's threads are still loading, show nothing
  // rather than flashing the current document's (differently-filtered)
  // threads under the "as of vN" heading.
  const suggestionSource = historicalVersionLoading ? [] : historicalVersion ? historicalVersion.suggestions : doc.suggestions
  const threadSource = historicalVersionLoading ? [] : historicalVersion ? historicalVersion.threads : doc.threads
  const activeSuggestions = viewingHistory
    ? suggestionSource
    : suggestionSource.filter((suggestion) => suggestion.state === "pending" && suggestion.anchor.status === "active")
  const suggestionThreadIds = new Set(suggestionSource.map((suggestion) => suggestion.thread?.id).filter((id): id is number => id != null))
  const activeCommentThreads = viewingHistory
    ? threadSource.filter((thread) => !suggestionThreadIds.has(thread.id))
    : threadSource.filter((thread) => thread.state === "open" && thread.anchor.status === "active" && !suggestionThreadIds.has(thread.id))

  // Comments and suggestions are combined into one document-order list --
  // not rendered as two separate groups -- so the rail reads top to bottom
  // in the same order the anchors appear in the document, and the layout
  // cascade below can treat them uniformly.
  const entries: RailEntry[] = [
    ...activeCommentThreads.map((thread): RailEntry => ({
      kind: "thread",
      id: `thread-${thread.id}`,
      anchorStart: thread.anchor.last_known_start_offset ?? thread.anchor.start_offset ?? 0,
      thread
    })),
    ...activeSuggestions.map((suggestion): RailEntry => ({
      kind: "suggestion",
      id: `suggestion-${suggestion.id}`,
      anchorStart: suggestion.anchor.last_known_start_offset ?? suggestion.anchor.start_offset ?? 0,
      suggestion
    }))
  ].sort((a, b) => a.anchorStart - b.anchorStart)

  return { viewingHistory, entries }
}

function ThreadPanel({
  canComment,
  canReviewSuggestions,
  commentPending,
  compact,
  composerRef,
  doc,
  drawerDismissed,
  drawerOpen,
  historicalVersion,
  historicalVersionLoading,
  focusedSuggestionId,
  focusedThreadId,
  narrowView,
  railEntries,
  railLayout,
  railContainerRef,
  railStackRef,
  readOnly,
  replyBodies,
  replyPending,
  selection,
  suggestionRefs,
  threadRefs,
  onComment,
  onDismissDrawer,
  onDrawerOpenChange,
  onFocus,
  onFocusSuggestion,
  onReply,
  onReplyChange,
  onResolve,
  onReview
}: {
  canComment: boolean
  canReviewSuggestions: boolean
  commentPending: boolean
  compact: boolean
  composerRef: React.MutableRefObject<HTMLInputElement | null>
  doc: DesignDocDetail
  drawerDismissed: boolean
  drawerOpen: boolean
  historicalVersion: { version: DesignDocVersion; threads: DesignDocThread[]; suggestions: DesignDocSuggestion[] } | null
  historicalVersionLoading: boolean
  focusedSuggestionId: number | null
  focusedThreadId: number | null
  narrowView: boolean
  railEntries: RailEntry[]
  railLayout: RailLayout
  railContainerRef: React.MutableRefObject<HTMLDivElement | null>
  railStackRef: React.MutableRefObject<HTMLDivElement | null>
  readOnly: boolean
  replyBodies: Record<number, string>
  replyPending: boolean
  selection: SelectionRange
  suggestionRefs: React.MutableRefObject<Record<number, HTMLDivElement | null>>
  threadRefs: React.MutableRefObject<Record<number, HTMLDivElement | null>>
  onComment: (body: string, onSuccess: () => void) => void
  onDismissDrawer: () => void
  onDrawerOpenChange: (open: boolean) => void
  onFocus: (threadId: number) => void
  onFocusSuggestion: (suggestionId: number) => void
  onReply: (threadId: number) => void
  onReplyChange: (threadId: number, body: string) => void
  onResolve: (threadId: number) => void
  onReview: (id: number, decision: "accept" | "reject") => void
}) {
  const { t } = useT("design_docs")
  const [commentBody, setCommentBody] = useState("")
  const viewingHistory = historicalVersionLoading || historicalVersion != null
  const interactionsReadOnly = readOnly || viewingHistory
  const hasSelection = selection.end > selection.start && !interactionsReadOnly && canComment
  const railStackShift = !viewingHistory ? railLayout.stackShift : 0

  function submitCommentOnShortcut(event: KeyboardEvent<HTMLInputElement>) {
    if (event.key !== "Enter" || (!event.metaKey && !event.ctrlKey)) return
    if (commentPending || commentBody.trim().length === 0) return

    event.preventDefault()
    onComment(commentBody, () => setCommentBody(""))
  }

  const selectionComposer = hasSelection ? (
    <div className="rounded border border-brand/30 bg-brand/5 p-3 dark:border-brand/40 dark:bg-brand/10">
      <p className="text-xs font-medium text-text-secondary">{t("new_comment_on_selection")}</p>
      <p className="mt-2 line-clamp-3 rounded bg-surface p-2 text-xs text-text-secondary ring-1 ring-border">{selection.selectedText || selection.text}</p>
      <div className="mt-3 flex gap-2">
        <Input
          aria-label={t("aria_new_thread_comment")}
          onChange={(event) => setCommentBody(event.target.value)}
          onKeyDown={submitCommentOnShortcut}
          placeholder={t("comment")}
          ref={composerRef}
          value={commentBody}
        />
        <Button
          disabled={commentPending || commentBody.trim().length === 0}
          onClick={() => onComment(commentBody, () => setCommentBody(""))}
          size="sm"
          variant="secondary"
        >
          {t("comment")}
        </Button>
      </div>
    </div>
  ) : null
  const loadingIndicator = historicalVersionLoading ? <p className="text-sm text-gray-500 dark:text-gray-400">{t("loading")}</p> : null
  const emptyState =
    !historicalVersionLoading && railEntries.length === 0 ? (
      <p className="text-sm text-gray-500 dark:text-gray-400">{viewingHistory ? t("empty_threads_for_version") : t("empty_threads")}</p>
    ) : null

  // Narrow view (compact chat tabs, or a mobile-width repository/index
  // route) replaces the always-visible side rail with a bottom-docked
  // drawer, collapsed by default to a slim comment-count bar. It reuses
  // CommentThreadCard/SuggestionThreadCard directly rather than the rail's
  // absolute-positioned, anchor-aligned stack -- there is no adjacent
  // document column for cards to line up next to at this width.
  //
  // `sticky` only inside `compact` (a chat workspace tab, which renders this
  // inside its own `overflow-y-auto` side panel -- WorkspaceDesignDocs.tsx --
  // with no transform/filter ancestor to scope `fixed` to that panel; a
  // `fixed` drawer there would escape to the full browser viewport and
  // overlay the unrelated main chat conversation next to it, not just this
  // panel). On a real narrow *page* (the `/design_docs/:id` route, not
  // embedded in chat), the drawer's own parent `<aside>` is only ever as
  // tall as the drawer itself, so `sticky` has no room to travel and the
  // drawer just renders in normal document flow -- appearing at the very
  // bottom of the scrolled page instead of staying docked to the viewport
  // while the document scrolls underneath it. `fixed` is the correct tool
  // for that "always visible regardless of scroll position" behavior; the
  // editor reserves matching bottom padding (see the `pb-14` class next to
  // `narrowView && !compact` above) so the fixed bar never covers the last
  // lines of document content.
  if (narrowView) {
    if (drawerDismissed) return null

    const positioningClass = compact ? "sticky bottom-0" : "fixed inset-x-0 bottom-0"

    return (
      <div className={`${positioningClass} z-40 border-t border-border bg-surface shadow-lg`} data-testid="design-doc-comment-drawer">
        <div className="flex items-center gap-1 pr-2">
          <button
            aria-controls="design-doc-comment-drawer-panel"
            aria-expanded={drawerOpen}
            className="flex flex-1 items-center justify-between px-4 py-2 text-sm font-medium text-text-primary"
            onClick={() => onDrawerOpenChange(!drawerOpen)}
            type="button"
          >
            <span>{t("comment_drawer_count", { count: railEntries.length })}</span>
            <span aria-hidden="true">{drawerOpen ? "▾" : "▴"}</span>
          </button>
          <DismissButton label={t("close_comment_drawer")} onClick={onDismissDrawer} size="sm" />
        </div>
        {drawerOpen ? (
          <NarrowDrawerPanel>
            {selectionComposer}
            {loadingIndicator}
            {emptyState}
            {railEntries.map((entry) =>
              entry.kind === "thread" ? (
                <CommentThreadCard
                  focused={focusedThreadId === entry.thread.id}
                  key={entry.id}
                  readOnly={interactionsReadOnly}
                  replyBody={replyBodies[entry.thread.id] ?? ""}
                  replyPending={replyPending}
                  thread={entry.thread}
                  threadRefs={threadRefs}
                  onFocus={onFocus}
                  onReply={onReply}
                  onReplyChange={onReplyChange}
                  onResolve={onResolve}
                />
              ) : (
                <SuggestionThreadCard
                  canReview={!interactionsReadOnly && canReviewSuggestions}
                  focused={focusedSuggestionId === entry.suggestion.id}
                  key={entry.id}
                  readOnly={interactionsReadOnly}
                  replyBody={entry.suggestion.thread ? (replyBodies[entry.suggestion.thread.id] ?? "") : ""}
                  replyPending={replyPending}
                  suggestion={entry.suggestion}
                  suggestionRefs={suggestionRefs}
                  onFocus={onFocusSuggestion}
                  onReply={onReply}
                  onReplyChange={onReplyChange}
                  onReview={onReview}
                />
              )
            )}
          </NarrowDrawerPanel>
        ) : null}
      </div>
    )
  }

  return (
    <Panel className="relative min-h-[36rem]">
      <SectionHeading as="h3">{t("threads")}</SectionHeading>
      {historicalVersion ? (
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("viewing_version_read_only", { number: historicalVersion.version.version_number })}</p>
      ) : null}
      <div className="relative mt-3 space-y-3">
        {selectionComposer}
        {loadingIndicator}
        {emptyState}
        <div
          className="overflow-hidden max-xl:!pb-0"
          data-testid="design-doc-rail-clip"
          ref={railContainerRef}
          style={railStackShift > 0 ? { paddingBottom: railStackShift } : undefined}
        >
          <div
            className="space-y-3 max-xl:!transform-none"
            data-testid="design-doc-rail-stack"
            ref={railStackRef}
            style={{ transform: railStackShift !== 0 ? `translateY(${railStackShift}px)` : undefined }}
          >
            {railEntries.map((entry, index) =>
              entry.kind === "thread" ? (
                <CommentThreadCard
                  focused={focusedThreadId === entry.thread.id}
                  key={entry.id}
                  readOnly={interactionsReadOnly}
                  replyBody={replyBodies[entry.thread.id] ?? ""}
                  replyPending={replyPending}
                  style={viewingHistory ? undefined : { marginTop: index === 0 ? 0 : railLayout.margins[entry.id] }}
                  thread={entry.thread}
                  threadRefs={threadRefs}
                  onFocus={onFocus}
                  onReply={onReply}
                  onReplyChange={onReplyChange}
                  onResolve={onResolve}
                />
              ) : (
                <SuggestionThreadCard
                  canReview={!interactionsReadOnly && canReviewSuggestions}
                  focused={focusedSuggestionId === entry.suggestion.id}
                  key={entry.id}
                  readOnly={interactionsReadOnly}
                  replyBody={entry.suggestion.thread ? (replyBodies[entry.suggestion.thread.id] ?? "") : ""}
                  replyPending={replyPending}
                  style={viewingHistory ? undefined : { marginTop: index === 0 ? 0 : railLayout.margins[entry.id] }}
                  suggestion={entry.suggestion}
                  suggestionRefs={suggestionRefs}
                  onFocus={onFocusSuggestion}
                  onReply={onReply}
                  onReplyChange={onReplyChange}
                  onReview={onReview}
                />
              )
            )}
          </div>
        </div>
      </div>
    </Panel>
  )
}

// Mounts only while the narrow drawer is open (see ThreadPanel), so the
// "collapsed" state genuinely removes its contents from the DOM. The
// `entered` flip one frame after mount is the standard CSS-transition-on-
// mount trick: starting the transform/opacity classes pre-mount and
// switching them post-mount (rather than rendering the "entered" classes
// immediately) gives the browser a first paint to transition from, so the
// panel visibly slides/fades up instead of just appearing.
function NarrowDrawerPanel({ children }: { children: ReactNode }) {
  const [entered, setEntered] = useState(false)

  useEffect(() => {
    const frame = window.requestAnimationFrame(() => setEntered(true))
    return () => window.cancelAnimationFrame(frame)
  }, [])

  return (
    <div
      className={`max-h-[25vh] space-y-3 overflow-y-auto border-t border-border p-3 transition-all duration-200 ease-out ${entered ? "translate-y-0 opacity-100" : "translate-y-3 opacity-0"}`}
      id="design-doc-comment-drawer-panel"
      style={{ height: "25vh" }}
    >
      {children}
    </div>
  )
}

function CommentThreadCard({
  focused,
  readOnly = false,
  replyBody,
  replyPending,
  style,
  thread,
  threadRefs,
  onFocus,
  onReply,
  onReplyChange,
  onResolve
}: {
  focused: boolean
  readOnly?: boolean
  replyBody: string
  replyPending: boolean
  style?: React.CSSProperties
  thread: DesignDocThread
  threadRefs: React.MutableRefObject<Record<number, HTMLDivElement | null>>
  onFocus: (threadId: number) => void
  onReply: (threadId: number) => void
  onReplyChange: (threadId: number, body: string) => void
  onResolve: (threadId: number) => void
}) {
  const { t } = useT("design_docs")

  return (
    <div
      className={`rounded border p-3 transition ${focused ? "border-amber-400 bg-amber-50 dark:border-amber-500 dark:bg-amber-950/30" : "border-gray-200 dark:border-gray-700"}`}
      data-anchor-offset={thread.anchor.last_known_start_offset ?? thread.anchor.start_offset}
      onClick={() => onFocus(thread.id)}
      ref={(element) => {
        threadRefs.current[thread.id] = element
      }}
      style={style}
    >
      <ThreadCardHeader
        labels={
          <>
            <StatusLabel value="comment" />
            {thread.anchor.status !== "active" ? <StatusLabel value={thread.anchor.status} /> : null}
          </>
        }
        action={
          readOnly ? null : (
            <Button
              onClick={(event) => {
                event.stopPropagation()
                onResolve(thread.id)
              }}
              size="sm"
              variant="secondary"
            >
              {t("resolve")}
            </Button>
          )
        }
      />
      <ThreadAgentRunStatus run={thread.agent_run} />
      <p className="mt-2 rounded bg-gray-50 p-2 text-xs text-gray-600 dark:bg-gray-800 dark:text-gray-300">
        {thread.anchor.selected_text || thread.anchor.selected_markdown || t("selection")}
      </p>
      <ThreadComments comments={thread.comments} />
      {readOnly ? null : (
        <ThreadReplyForm
          label={t("reply_to_thread", { id: thread.id })}
          replyBody={replyBody}
          replyPending={replyPending}
          threadId={thread.id}
          onReply={onReply}
          onReplyChange={onReplyChange}
        />
      )}
    </div>
  )
}

function SuggestionThreadCard({
  canReview,
  focused,
  readOnly = false,
  replyBody,
  replyPending,
  style,
  suggestion,
  suggestionRefs,
  onFocus,
  onReply,
  onReplyChange,
  onReview
}: {
  canReview: boolean
  focused: boolean
  readOnly?: boolean
  replyBody: string
  replyPending: boolean
  style?: React.CSSProperties
  suggestion: DesignDocSuggestion
  suggestionRefs: React.MutableRefObject<Record<number, HTMLDivElement | null>>
  onFocus: (suggestionId: number) => void
  onReply: (threadId: number) => void
  onReplyChange: (threadId: number, body: string) => void
  onReview: (id: number, decision: "accept" | "reject") => void
}) {
  const { t } = useT("design_docs")
  const thread = suggestion.thread

  return (
    <div
      className={`rounded border p-3 transition ${focused ? "border-amber-400 bg-amber-50 dark:border-amber-500 dark:bg-amber-950/30" : "border-gray-200 dark:border-gray-700"}`}
      data-anchor-offset={suggestion.anchor.last_known_start_offset ?? suggestion.anchor.start_offset}
      onClick={() => onFocus(suggestion.id)}
      ref={(element) => {
        suggestionRefs.current[suggestion.id] = element
      }}
      style={style}
    >
      <ThreadCardHeader
        labels={
          <>
            <StatusLabel value="suggestion" />
            <StatusLabel value={suggestion.render_mode === "block" ? "block" : "inline"} />
            {suggestion.anchor.status !== "active" ? <StatusLabel value={suggestion.anchor.status} /> : null}
            {readOnly && suggestion.state !== "pending" ? <StatusLabel value={suggestion.state} /> : null}
          </>
        }
        action={
          <p className="text-xs text-gray-500 dark:text-gray-400">
            <RelativeTimestamp value={suggestion.created_at} />
          </p>
        }
      />
      {thread ? <ThreadAgentRunStatus run={thread.agent_run} /> : null}
      {suggestion.render_mode === "block" ? <BlockSuggestionDiff suggestion={suggestion} /> : <InlineSuggestionDiff suggestion={suggestion} />}
      {suggestion.change_summary ? <p className="mt-2 text-sm text-gray-600 dark:text-gray-300">{suggestion.change_summary}</p> : null}
      {thread ? <ThreadComments comments={thread.comments} /> : null}
      {thread && !readOnly ? (
        <ThreadReplyForm
          label={t("reply_to_suggestion", { id: suggestion.id })}
          replyBody={replyBody}
          replyPending={replyPending}
          threadId={thread.id}
          onReply={onReply}
          onReplyChange={onReplyChange}
        />
      ) : null}
      {readOnly ? null : canReview ? (
        <div className="mt-3 flex gap-2">
          <Button
            onClick={(event) => {
              event.stopPropagation()
              onReview(suggestion.id, "accept")
            }}
            size="sm"
            variant="success"
          >
            {t("accept")}
          </Button>
          <Button
            onClick={(event) => {
              event.stopPropagation()
              onReview(suggestion.id, "reject")
            }}
            size="sm"
            variant="secondary"
          >
            {t("reject")}
          </Button>
        </div>
      ) : (
        <p className="mt-3 text-xs text-gray-500 dark:text-gray-400">{t("pending_owner_review")}</p>
      )}
    </div>
  )
}

function InlineSuggestionDiff({ suggestion }: { suggestion: DesignDocSuggestion }) {
  return (
    <div className="mt-2 grid gap-2 text-xs">
      <del className="rounded bg-warning/10 p-2 text-warning">{suggestion.original_markdown}</del>
      <ins className="rounded bg-success/10 p-2 text-success no-underline">{suggestion.proposed_markdown}</ins>
    </div>
  )
}

function BlockSuggestionDiff({ suggestion }: { suggestion: DesignDocSuggestion }) {
  const { t } = useT("design_docs")

  return (
    <div className="mt-2 overflow-hidden rounded border border-border text-xs">
      <div className="border-b border-border bg-warning/10 px-2 py-1 font-medium text-warning">{t("current")}</div>
      <pre className="max-h-56 overflow-auto whitespace-pre-wrap break-words bg-surface p-2 font-mono text-text-secondary">{suggestion.original_markdown}</pre>
      <div className="border-y border-border bg-success/10 px-2 py-1 font-medium text-success">{t("proposed")}</div>
      <pre className="max-h-72 overflow-auto whitespace-pre-wrap break-words bg-surface p-2 font-mono text-text-primary">{suggestion.proposed_markdown}</pre>
    </div>
  )
}

function ThreadCardHeader({ action, labels }: { action: React.ReactNode; labels: React.ReactNode }) {
  return (
    <div className="flex items-center justify-between gap-2">
      <div className="flex flex-wrap items-center gap-2">{labels}</div>
      {action}
    </div>
  )
}

function ThreadComments({ comments }: { comments: DesignDocThread["comments"] }) {
  if (comments.length === 0) return null

  return (
    <div className="mt-2 space-y-2 border-l-2 border-gray-200 pl-3 dark:border-gray-700">
      {comments.map((comment) => (
        <div className="text-sm text-gray-800 dark:text-gray-200" key={comment.id}>
          <Markdown className="text-sm text-gray-800 dark:text-gray-200" text={comment.body} />
          <p className="mt-0.5 text-xs text-gray-500 dark:text-gray-400">
            {comment.author?.name || (comment.author_kind === "agent" ? "Syrus" : comment.author_kind)}
          </p>
        </div>
      ))}
    </div>
  )
}

function ThreadAgentRunStatus({ run }: { run: DesignDocThread["agent_run"] }) {
  const { t } = useT("design_docs")

  if (!run) return null

  const message =
    run.status === "queued" || run.status === "running"
      ? t("agent_run.drafting")
      : run.status === "failed"
        ? run.error_message
          ? t("agent_run.failed_with_error", { error: run.error_message })
          : t("agent_run.failed")
        : run.status === "canceled"
          ? t("agent_run.canceled")
          : run.result_summary || t("agent_run.finished")
  const tone =
    run.status === "failed"
      ? "border-red-200 bg-red-50 text-red-700 dark:border-red-800 dark:bg-red-950/40 dark:text-red-200"
      : run.status === "queued" || run.status === "running"
        ? "border-amber-200 bg-amber-50 text-amber-800 dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-200"
        : "border-green-200 bg-green-50 text-green-700 dark:border-green-800 dark:bg-green-950/40 dark:text-green-200"

  return <p className={`mt-2 rounded border px-2 py-1 text-xs break-words ${tone}`}>{message}</p>
}

function ThreadReplyForm({
  label,
  replyBody,
  replyPending,
  threadId,
  onReply,
  onReplyChange
}: {
  label: string
  replyBody: string
  replyPending: boolean
  threadId: number
  onReply: (threadId: number) => void
  onReplyChange: (threadId: number, body: string) => void
}) {
  const { t } = useT("design_docs")

  function submitReplyOnShortcut(event: KeyboardEvent<HTMLInputElement>) {
    if (event.key !== "Enter" || (!event.metaKey && !event.ctrlKey)) return
    if (replyPending || replyBody.trim().length === 0) return

    event.preventDefault()
    event.stopPropagation()
    onReply(threadId)
  }

  return (
    <div className="mt-3 flex gap-2">
      <Input
        aria-label={label}
        onClick={(event) => event.stopPropagation()}
        onChange={(event) => onReplyChange(threadId, event.target.value)}
        onKeyDown={submitReplyOnShortcut}
        placeholder={t("reply")}
        value={replyBody}
      />
      <Button
        disabled={replyPending || replyBody.trim().length === 0}
        onClick={(event) => {
          event.stopPropagation()
          onReply(threadId)
        }}
        size="sm"
        variant="secondary"
      >
        {t("reply")}
      </Button>
    </div>
  )
}

function CommentIcon() {
  return (
    <svg
      aria-hidden="true"
      className="h-4 w-4"
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="2"
      viewBox="0 0 24 24"
    >
      <path d="M21 15a4 4 0 0 1-4 4H8l-5 3V7a4 4 0 0 1 4-4h10a4 4 0 0 1 4 4z" />
    </svg>
  )
}

function selectionAffordanceStyle(rect: SelectionRect) {
  const iconWidth = 36
  const inset = 8
  const gap = 8
  const preferredTop = rect.top - iconWidth - gap

  if (preferredTop >= inset) {
    return {
      left: `${clampAffordanceLeft(rect.left, rect.containerWidth)}px`,
      top: `${preferredTop}px`
    }
  }

  if (rect.width > 0) {
    const rightSideLeft = rect.left + rect.width + gap
    if (rightSideLeft + iconWidth <= rect.containerWidth - inset) {
      return { left: `${rightSideLeft}px`, top: `${inset}px` }
    }

    const leftSideLeft = rect.left - iconWidth - gap
    if (leftSideLeft >= inset) return { left: `${leftSideLeft}px`, top: `${inset}px` }
  }

  return {
    left: `${clampAffordanceLeft(rect.left, rect.containerWidth)}px`,
    top: `${inset}px`
  }
}

function clampAffordanceLeft(left: number, containerWidth: number) {
  const iconWidth = 36
  const inset = 8
  const maxLeft = Math.max(inset, containerWidth - iconWidth - inset)
  return Math.min(Math.max(left, inset), maxLeft)
}

function fallbackAnchorTop({
  anchorStart,
  containerTop,
  draft,
  markerRoot
}: {
  anchorStart: number | null | undefined
  containerTop: number
  draft: string
  markerRoot: HTMLElement | null
}) {
  if (anchorStart == null || !markerRoot) return null

  const sourceElement = Array.from(markerRoot.querySelectorAll("[data-source-start][data-source-end]")).find((element) => {
    const start = Number((element as HTMLElement).dataset.sourceStart)
    const end = Number((element as HTMLElement).dataset.sourceEnd)
    return Number.isFinite(start) && Number.isFinite(end) && start <= anchorStart && end > anchorStart
  }) as HTMLElement | undefined
  if (sourceElement) return sourceElement.getBoundingClientRect().top - containerTop

  const rootTop = markerRoot.getBoundingClientRect().top - containerTop
  const lineHeight = 24
  const lineIndex = draft.slice(0, anchorStart).split("\n").length - 1
  return rootTop + 16 + lineIndex * lineHeight
}

function Panel({ children, className = "", tone = "default" }: { children: React.ReactNode; className?: string; tone?: "default" | "error" }) {
  if (tone === "error")
    return (
      <Notice className={className} tone="danger">
        {children}
      </Notice>
    )

  return <Section.Root className={className}>{children}</Section.Root>
}

function StatusLabel({ value }: { value: string }) {
  const { t } = useT("design_docs")
  const key = value.toLowerCase().replace(/\s+/g, "_")
  return <TonePill tone="gray">{t(`status.${key}`, { defaultValue: value })}</TonePill>
}

function scopeDocs(docs: DesignDocSummary[], chatId?: number, designDocIds: number[] = []) {
  const scopedIds = new Set(designDocIds.map(String))
  return docs.filter((doc) => {
    if (chatId && doc.origin_chat_session_id !== chatId && !scopedIds.has(String(doc.id))) return false
    return true
  })
}

function smartFolderIdFromSearch(search: string) {
  const raw = new URLSearchParams(search).get("smart_folder_id")
  if (!raw) return null

  const id = Number(raw)
  return Number.isInteger(id) ? id : null
}

function anchorPayload(selection: SelectionRange) {
  return {
    start_offset: selection.start,
    end_offset: selection.end,
    selected_markdown: selection.text,
    selected_text: selection.selectedText
  }
}

function markdownToWysiwygHtml(
  markdown: string,
  highlights: AnchorHighlight[] = [],
  focusedThreadId: number | null = null,
  focusedSuggestionId: number | null = null
) {
  const context: WysiwygRenderContext = { renderedSuggestionIds: new Set(), renderedWholeSuggestionIds: new Set() }
  return markdownToWysiwygHtmlWithContext(markdown, highlights, focusedThreadId, focusedSuggestionId, context)
}

function markdownToWysiwygHtmlWithContext(
  markdown: string,
  highlights: AnchorHighlight[] = [],
  focusedThreadId: number | null = null,
  focusedSuggestionId: number | null = null,
  context: WysiwygRenderContext
) {
  const lines = markdown.replace(/\r\n?/g, "\n").split("\n")
  const blocks: string[] = []
  let index = 0
  let offset = 0

  while (index < lines.length) {
    const line = lines[index]
    if (line.trim() === "") {
      offset += line.length + 1
      index += 1
      continue
    }

    const blockSuggestion = wholeMarkdownBlockSuggestionAt(highlights, offset, context)
    if (blockSuggestion) {
      blocks.push(renderWholeSuggestionBlockHtml(blockSuggestion, focusedThreadId, focusedSuggestionId, context))
      while (index < lines.length && offset < blockSuggestion.end) {
        offset += lines[index].length + 1
        index += 1
      }
      continue
    }

    const fence = parseWysiwygFenceStart(line)
    if (fence) {
      const codeLines: string[] = []
      offset += line.length + 1
      index += 1
      while (index < lines.length && !isWysiwygFenceClose(lines[index], fence.marker.length)) {
        codeLines.push(lines[index])
        offset += lines[index].length + 1
        index += 1
      }
      if (index < lines.length) {
        offset += lines[index].length + 1
        index += 1
      }
      const languageAttr = fence.languageHint ? ` data-code-language="${escapeHtml(fence.languageHint)}"` : ""
      blocks.push(`<pre${languageAttr}><code>${escapeHtml(codeLines.join("\n"))}</code></pre>`)
      continue
    }

    if (/^\s*(?:---+|\*\*\*+)\s*$/.test(line)) {
      blocks.push("<hr>")
      offset += line.length + 1
      index += 1
      continue
    }

    const heading = line.match(/^(#{1,4})\s+(.+)$/)
    if (heading) {
      const level = heading[1].length
      const headingOffset = offset + heading[1].length + 1
      blocks.push(`<h${level}>${renderWysiwygInline(heading[2], highlights, headingOffset, focusedThreadId, focusedSuggestionId, context)}</h${level}>`)
      offset += line.length + 1
      index += 1
      continue
    }

    if (/^\s*>\s?/.test(line)) {
      const quoteLines: string[] = []
      while (index < lines.length && /^\s*>\s?/.test(lines[index])) {
        quoteLines.push(lines[index].replace(/^\s*>\s?/, ""))
        offset += lines[index].length + 1
        index += 1
      }
      blocks.push(`<blockquote>${markdownToWysiwygHtmlWithContext(quoteLines.join("\n"), [], null, null, context)}</blockquote>`)
      continue
    }

    if (isWysiwygTableStart(lines, index)) {
      const table = renderWysiwygTable(lines, index, offset, highlights, focusedThreadId, focusedSuggestionId, context)
      blocks.push(table.html)
      index = table.nextIndex
      offset = table.nextOffset
      continue
    }

    if (wysiwygListMarker(line)) {
      const list = renderWysiwygList(lines, index, offset, highlights, focusedThreadId, focusedSuggestionId, context)
      blocks.push(list.html)
      index = list.nextIndex
      offset = list.nextOffset
      continue
    }

    const paragraph: Array<{ html: string; hardBreak: boolean }> = []
    do {
      const paragraphLine = lines[index]
      const leading = paragraphLine.length - paragraphLine.trimStart().length
      const lineStart = offset + leading
      const lineEnd = offset + paragraphLine.length
      if (!isFullyCoveredByRenderedWholeSuggestion(highlights, lineStart, lineEnd, context)) {
        const softLine = wysiwygParagraphLine(paragraphLine)
        paragraph.push({
          html: renderWysiwygInline(softLine.text, highlights, lineStart, focusedThreadId, focusedSuggestionId, context),
          hardBreak: softLine.hardBreak
        })
      }
      offset += paragraphLine.length + 1
      index += 1
    } while (index < lines.length && lines[index].trim() !== "" && !startsWysiwygBlock(lines, index))
    if (paragraph.length > 0) blocks.push(`<p>${renderWysiwygParagraph(paragraph)}</p>`)
  }

  return blocks.join("")
}

function parseWysiwygFenceStart(line: string): WysiwygFenceStart | null {
  const match = line.match(/^\s*(`{3,})([^`]*)$/)
  if (!match) return null

  const info = match[2].trim()
  return { marker: match[1], languageHint: info ? info.split(/\s+/)[0] : null }
}

function isWysiwygFenceClose(line: string, markerLength: number) {
  const match = line.match(/^\s*(`{3,})\s*$/)
  return Boolean(match && match[1].length >= markerLength)
}

function wysiwygParagraphLine(line: string) {
  const hardBreak = /(?: {2,}|\\)$/.test(line)
  const text = hardBreak && line.trimEnd().endsWith("\\") ? line.trim().slice(0, -1).trimEnd() : line.trim()

  return { text, hardBreak }
}

function renderWysiwygParagraph(lines: Array<{ html: string; hardBreak: boolean }>) {
  return lines
    .map((line, index) => {
      if (index === lines.length - 1) return line.html

      return `${line.html}${line.hardBreak ? "<br>" : " "}`
    })
    .join("")
}

function wholeMarkdownBlockSuggestionAt(highlights: AnchorHighlight[], offset: number, context: WysiwygRenderContext) {
  return (
    highlights.find((highlight) => {
      if (highlight.kind !== "suggestion" || context.renderedSuggestionIds.has(highlight.id)) return false
      if (highlight.start > offset || highlight.end <= offset) return false

      const original = highlight.originalMarkdown ?? ""
      const proposed = highlight.proposedMarkdown ?? ""
      return (
        highlight.renderMode === "block" ||
        ((crossesMarkdownBlockBoundary(original) || crossesMarkdownBlockBoundary(proposed)) && inlineSuggestionDiff(original, proposed).mode === "whole")
      )
    }) ?? null
  )
}

function renderWholeSuggestionBlockHtml(
  highlight: AnchorHighlight,
  focusedThreadId: number | null,
  focusedSuggestionId: number | null,
  context: WysiwygRenderContext
) {
  context.renderedSuggestionIds.add(highlight.id)
  context.renderedWholeSuggestionIds.add(highlight.id)

  const focused = highlight.threadId === focusedThreadId || highlight.suggestionId === focusedSuggestionId
  const suggestionAttrs = highlight.suggestionId ? ` data-suggestion-id="${highlight.suggestionId}"` : ""
  const className = focused
    ? "block rounded-sm bg-amber-300/70 px-1 py-0.5 ring-1 ring-amber-500 dark:bg-amber-500/50"
    : "block rounded-sm bg-surface-raised px-1 py-0.5"
  const original = highlight.originalMarkdown ?? ""
  const proposed = highlight.proposedMarkdown ?? ""

  return [
    `<div class="${className}" data-anchor-highlight="${highlight.id}" data-anchor-status="${escapeHtml(highlight.status)}" data-block-suggestion-state="${escapeHtml(highlight.suggestionState || "")}" data-inline-suggestion-state="${escapeHtml(highlight.suggestionState || "")}" data-original-markdown="${escapeHtml(original)}" data-serialized-original-markdown="${escapeHtml(original)}"${suggestionAttrs}>`,
    `<del class="block whitespace-pre-wrap text-warning decoration-warning decoration-2" data-review-original="true">${sourceSpan(original, highlight.start)}</del>`,
    `<ins class="block whitespace-pre-wrap text-success no-underline" data-review-decoration="true" data-review-proposed="true">${escapeHtml(proposed)}</ins>`,
    "</div>"
  ].join("")
}

function renderWysiwygInline(
  markdown: string,
  highlights: AnchorHighlight[] = [],
  baseOffset = 0,
  focusedThreadId: number | null = null,
  focusedSuggestionId: number | null = null,
  context: WysiwygRenderContext = { renderedSuggestionIds: new Set(), renderedWholeSuggestionIds: new Set() }
) {
  return inlineTokens(markdown, baseOffset)
    .map((token) => {
      const content = renderHighlightedHtml(token.text, highlights, token.sourceStart, focusedThreadId, focusedSuggestionId, context)
      if (token.kind === "code") return `<code>${content}</code>`
      if (token.kind === "strong") return `<strong>${content}</strong>`
      if (token.kind === "emphasis") return `<em>${content}</em>`
      if (token.kind === "strike") return `<del>${content}</del>`
      if (token.kind === "link") {
        const href = safeWysiwygHref(token.href || "")
        return href ? `<a href="${escapeHtml(href)}">${content}</a>` : content
      }

      return content
    })
    .join("")
}

export function wysiwygHtmlToMarkdown(element: HTMLElement | null) {
  if (!element) return ""

  return Array.from(element.childNodes)
    .map((node) => nodeToMarkdown(node))
    .filter((block) => block.trim().length > 0)
    .join("\n\n")
}

function nodeToMarkdown(node: ChildNode): string {
  if (node.nodeType === Node.TEXT_NODE) return node.textContent?.trim() ?? ""
  if (!(node instanceof HTMLElement)) return ""
  if (node.dataset.inlineSuggestionState) return originalMarkdownForSuggestionPreview(node).trim()
  if (node.dataset.reviewOriginal) return inlineMarkdownChildren(node).trim()
  if (isReviewOnlyElement(node)) return ""

  if (node.tagName === "HR") return "---"
  if (node.tagName === "PRE") return fencedCodeMarkdown(node)
  if (node.tagName === "TABLE") return tableMarkdown(node)
  if (node.tagName === "DIV" && node.classList.contains("chat-prose-table-wrap")) {
    const table = node.querySelector("table")
    return table ? tableMarkdown(table) : inlineMarkdownText(node).trim()
  }
  if (node.tagName === "UL") return listMarkdown(node, 0)
  if (node.tagName === "OL") return listMarkdown(node, 0)
  if (node.tagName === "BLOCKQUOTE") return blockquoteMarkdown(node)

  const text = inlineMarkdownText(node).trim()
  if (text.length === 0) return ""

  if (/^H[1-4]$/.test(node.tagName)) return `${"#".repeat(Number(node.tagName.slice(1)))} ${text}`
  if (node.tagName === "LI") return listItemMarkdown(node, "-", 0)

  return text
}

function inlineMarkdownText(node: ChildNode): string {
  if (node.nodeType === Node.TEXT_NODE) return node.textContent ?? ""
  if (!(node instanceof HTMLElement)) return ""
  if (node.dataset.inlineSuggestionState) return originalMarkdownForSuggestionPreview(node)
  if (node.dataset.reviewOriginal) return inlineMarkdownChildren(node)
  if (isReviewOnlyElement(node)) return ""
  if (node.tagName === "BR") return "\n"
  if (node.tagName === "STRONG" || node.tagName === "B") return `**${inlineMarkdownChildren(node)}**`
  if (node.tagName === "EM" || node.tagName === "I") return `*${inlineMarkdownChildren(node)}*`
  if (node.tagName === "DEL" || node.tagName === "S") return `~~${inlineMarkdownChildren(node)}~~`
  if (node.tagName === "CODE" && node.parentElement?.tagName !== "PRE") return `\`${node.textContent ?? ""}\``
  if (node.tagName === "A") {
    const text = inlineMarkdownChildren(node)
    const href = safeWysiwygHref(node.getAttribute("href") ?? "")
    return href ? `[${text}](${href})` : text
  }
  if (node.childNodes.length === 0) return node.textContent ?? ""

  return inlineMarkdownChildren(node)
}

function inlineMarkdownChildren(node: HTMLElement) {
  return Array.from(node.childNodes)
    .map((child) => inlineMarkdownText(child))
    .join("")
}

function originalMarkdownForSuggestionPreview(node: HTMLElement) {
  return (
    node.dataset.serializedOriginalMarkdown ??
    node.dataset.originalMarkdown ??
    node.querySelector("[data-review-original]")?.textContent ??
    node.querySelector("del")?.textContent ??
    ""
  )
}

function isReviewOnlyElement(node: HTMLElement) {
  return Boolean(node.dataset.reviewDecoration) || Boolean(node.closest("[data-inline-suggestion-state]") && node.matches("ins, [data-review-proposed]"))
}

function fencedCodeMarkdown(node: HTMLElement) {
  const code = node.querySelector("code")?.textContent ?? node.textContent ?? ""
  const longestFence = code.match(/`{3,}/g)?.reduce((longest, fence) => Math.max(longest, fence.length), 2) ?? 2
  const fence = "`".repeat(longestFence + 1)
  const language = node.dataset.codeLanguage ?? ""
  return `${fence}${language}\n${code}\n${fence}`
}

function tableMarkdown(node: HTMLElement) {
  const headers = Array.from(node.querySelectorAll("thead th")).map((cell) => inlineMarkdownText(cell).trim())
  if (headers.length === 0) return inlineMarkdownText(node).trim()

  const rows = Array.from(node.querySelectorAll("tbody tr")).map((row) => {
    const cells = Array.from(row.querySelectorAll("td")).map((cell) => inlineMarkdownText(cell).trim())
    while (cells.length < headers.length) cells.push("")
    return cells.slice(0, headers.length)
  })

  return [tableRowMarkdown(headers), tableRowMarkdown(headers.map(() => "---")), ...rows.map((row) => tableRowMarkdown(row))].join("\n")
}

function tableRowMarkdown(cells: string[]) {
  return `| ${cells.join(" | ")} |`
}

function listMarkdown(node: HTMLElement, depth: number): string {
  return Array.from(node.children)
    .filter((child): child is HTMLElement => child instanceof HTMLElement && child.tagName === "LI")
    .map((item, index) => {
      const marker = node.tagName === "OL" ? `${Number(item.getAttribute("value")) || index + 1}.` : "-"
      return listItemMarkdown(item, marker, depth)
    })
    .join("\n")
}

function listItemMarkdown(node: HTMLElement, marker: string, depth: number): string {
  const nestedLists: HTMLElement[] = []
  const inlineParts: string[] = []

  Array.from(node.childNodes).forEach((child) => {
    if (child instanceof HTMLElement && (child.tagName === "UL" || child.tagName === "OL")) {
      nestedLists.push(child)
      return
    }

    inlineParts.push(inlineMarkdownText(child))
  })

  const indent = "   ".repeat(depth)
  const firstLine = `${indent}${marker} ${inlineParts.join("").trim()}`
  const nested: string[] = nestedLists.map((list) => listMarkdown(list, depth + 1)).filter(Boolean)
  return [firstLine, ...nested].join("\n")
}

function blockquoteMarkdown(node: HTMLElement) {
  const markdown = Array.from(node.childNodes)
    .map((child) => nodeToMarkdown(child))
    .filter((block) => block.trim().length > 0)
    .join("\n\n")

  return markdown
    .split("\n")
    .map((line) => `> ${line}`)
    .join("\n")
}

function startsWysiwygBlock(lines: string[], index: number) {
  return (
    Boolean(parseWysiwygFenceStart(lines[index])) ||
    Boolean(lines[index].match(/^(#{1,4})\s+(.+)$/)) ||
    /^\s*>\s?/.test(lines[index]) ||
    /^\s*(?:---+|\*\*\*+)\s*$/.test(lines[index]) ||
    Boolean(wysiwygListMarker(lines[index])) ||
    isWysiwygTableStart(lines, index)
  )
}

function isWysiwygTableStart(lines: string[], index: number) {
  return index + 1 < lines.length && lines[index].includes("|") && /^\s*\|?\s*:?-{3,}:?\s*(?:\|\s*:?-{3,}:?\s*)+\|?\s*$/.test(lines[index + 1])
}

function splitWysiwygTableRow(line: string) {
  return line
    .trim()
    .replace(/^\|/, "")
    .replace(/\|$/, "")
    .split("|")
    .map((cell) => cell.trim())
}

function splitWysiwygTableRowWithOffsets(line: string, rowOffset: number) {
  const cells = splitWysiwygTableRow(line)
  let searchFrom = 0

  return cells.map((cell) => {
    const sourceIndex = cell.length === 0 ? -1 : line.indexOf(cell, searchFrom)
    if (sourceIndex >= 0) searchFrom = sourceIndex + cell.length

    return {
      text: cell,
      sourceStart: rowOffset + (sourceIndex >= 0 ? sourceIndex : searchFrom)
    }
  })
}

function renderWysiwygTable(
  lines: string[],
  index: number,
  offset: number,
  highlights: AnchorHighlight[],
  focusedThreadId: number | null,
  focusedSuggestionId: number | null,
  context: WysiwygRenderContext
) {
  const headers = splitWysiwygTableRowWithOffsets(lines[index], offset)
  offset += lines[index].length + 1
  offset += lines[index + 1].length + 1
  index += 2

  const rows: Array<Array<{ text: string; sourceStart: number }>> = []
  while (index < lines.length && lines[index].includes("|") && lines[index].trim() !== "") {
    rows.push(splitWysiwygTableRowWithOffsets(lines[index], offset))
    offset += lines[index].length + 1
    index += 1
  }

  const headerHtml = headers
    .map((header) => `<th>${renderWysiwygInline(header.text, highlights, header.sourceStart, focusedThreadId, focusedSuggestionId, context)}</th>`)
    .join("")
  const bodyHtml = rows
    .map((row) => {
      const cells = headers.map((_header, cellIndex) => {
        const cell = row[cellIndex] || { text: "", sourceStart: offset }
        return `<td>${renderWysiwygInline(cell.text, highlights, cell.sourceStart, focusedThreadId, focusedSuggestionId, context)}</td>`
      })
      return `<tr>${cells.join("")}</tr>`
    })
    .join("")

  return {
    html: `<div class="chat-prose-table-wrap"><table><thead><tr>${headerHtml}</tr></thead><tbody>${bodyHtml}</tbody></table></div>`,
    nextIndex: index,
    nextOffset: offset
  }
}

function wysiwygListMarker(line: string) {
  const marker = line.match(/^(\s*)([-*+]|\d+[.)])\s+(.+)$/)
  if (!marker) return null

  return {
    content: marker[3],
    indent: marker[1].replace(/\t/g, "    ").length,
    ordered: /^\d/.test(marker[2]),
    prefixLength: marker[1].length + marker[2].length + 1,
    value: /^\d/.test(marker[2]) ? Number.parseInt(marker[2], 10) : undefined
  }
}

function renderWysiwygList(
  lines: string[],
  index: number,
  offset: number,
  highlights: AnchorHighlight[],
  focusedThreadId: number | null,
  focusedSuggestionId: number | null,
  context: WysiwygRenderContext
) {
  const firstMarker = wysiwygListMarker(lines[index])
  if (!firstMarker) return { html: "", nextIndex: index, nextOffset: offset }

  const items: string[] = []
  const { indent, ordered } = firstMarker

  while (index < lines.length) {
    const marker = wysiwygListMarker(lines[index])
    if (!marker || marker.indent !== indent || marker.ordered !== ordered) break

    if (isFullyCoveredByRenderedWholeSuggestion(highlights, offset, offset + lines[index].length, context)) {
      offset += lines[index].length + 1
      index += 1
      continue
    }

    let itemHtml = renderWysiwygInline(marker.content, highlights, offset + marker.prefixLength, focusedThreadId, focusedSuggestionId, context)
    offset += lines[index].length + 1
    index += 1

    while (index < lines.length) {
      const nestedMarker = wysiwygListMarker(lines[index])
      if (!nestedMarker || nestedMarker.indent <= indent) break

      const nested = renderWysiwygList(lines, index, offset, highlights, focusedThreadId, focusedSuggestionId, context)
      itemHtml += nested.html
      index = nested.nextIndex
      offset = nested.nextOffset
    }

    items.push(`<li${ordered && marker.value ? ` value="${marker.value}"` : ""}>${itemHtml}</li>`)
  }

  return {
    html: ordered ? `<ol start="${firstMarker.value ?? 1}">${items.join("")}</ol>` : `<ul>${items.join("")}</ul>`,
    nextIndex: index,
    nextOffset: offset
  }
}

function escapeHtml(value: string) {
  return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;")
}

function safeWysiwygHref(href: string) {
  if (href.startsWith("/") || href.startsWith("#")) return href

  try {
    const url = new URL(href, window.location.origin)
    return ["http:", "https:", "mailto:"].includes(url.protocol) ? href : null
  } catch (_error) {
    return null
  }
}

function buildAnchorHighlights(doc: DesignDocDetail): AnchorHighlight[] {
  const suggestionThreadIds = new Set(doc.suggestions.map((suggestion) => suggestion.thread?.id).filter((id): id is number => id != null))
  const threadHighlights = doc.threads
    .filter((thread) => thread.state === "open" && thread.anchor.anchor_kind === "range" && !suggestionThreadIds.has(thread.id))
    .map((thread) => {
      const start = thread.anchor.last_known_start_offset ?? thread.anchor.start_offset
      const end = thread.anchor.last_known_end_offset ?? thread.anchor.end_offset
      return {
        id: `thread-${thread.id}`,
        kind: "thread" as const,
        threadId: thread.id,
        status: thread.anchor.status,
        start: start ?? 0,
        end: end ?? start ?? 0
      }
    })

  const suggestionHighlights = doc.suggestions
    .filter((suggestion) => suggestion.state === "pending" && suggestion.anchor.anchor_kind === "range")
    .map((suggestion) => {
      const start = suggestion.anchor.last_known_start_offset ?? suggestion.anchor.start_offset
      const end = suggestion.anchor.last_known_end_offset ?? suggestion.anchor.end_offset
      return {
        id: `suggestion-${suggestion.id}`,
        kind: "suggestion" as const,
        suggestionId: suggestion.id,
        originalMarkdown: suggestion.original_markdown,
        proposedMarkdown: suggestion.proposed_markdown,
        renderMode: suggestion.render_mode,
        suggestionState: suggestion.state,
        status: suggestion.anchor.status,
        start: start ?? 0,
        end: end ?? start ?? 0
      }
    })

  return [...threadHighlights, ...suggestionHighlights]
    .filter((highlight) => highlight.status === "active" && highlight.end > highlight.start)
    .sort((a, b) => a.start - b.start || b.end - a.end)
}

function MarkdownSuggestionDiff({ diff, sourceText }: { diff: InlineSuggestionDiff; sourceText: string }) {
  if (diff.mode === "whole") {
    return (
      <>
        <del className="block whitespace-pre-wrap text-warning decoration-warning decoration-2">{sourceText}</del>
        <ins className="block whitespace-pre-wrap text-success no-underline">{diff.proposed}</ins>
      </>
    )
  }

  return (
    <>
      {diff.parts.map((part, index) => {
        if (part.kind === "equal") return <span key={index}>{part.text}</span>
        if (part.kind === "delete")
          return (
            <del className="text-warning decoration-warning decoration-2" key={index}>
              {part.text}
            </del>
          )
        return (
          <ins className="text-success no-underline" key={index}>
            {part.text}
          </ins>
        )
      })}
    </>
  )
}

function highlightTextSegments(text: string, highlights: AnchorHighlight[]) {
  const segments: Array<{ text: string; start: number; end: number; highlight: AnchorHighlight | null }> = []
  let cursor = 0

  for (const highlight of highlights) {
    const start = Math.max(0, Math.min(text.length, highlight.start))
    const end = Math.max(start, Math.min(text.length, highlight.end))
    if (end <= cursor) continue
    if (start > cursor) segments.push({ text: text.slice(cursor, start), start: cursor, end: start, highlight: null })
    segments.push({ text: text.slice(Math.max(start, cursor), end), start: Math.max(start, cursor), end, highlight })
    cursor = end
  }

  if (cursor < text.length) segments.push({ text: text.slice(cursor), start: cursor, end: text.length, highlight: null })
  return segments
}

function inlineTokens(markdown: string, baseOffset: number): InlineToken[] {
  const tokens: InlineToken[] = []
  let index = 0

  while (index < markdown.length) {
    const strong = markdown.slice(index).match(/^\*\*([^*]+)\*\*/)
    if (strong) {
      tokens.push({ kind: "strong", text: strong[1], sourceStart: baseOffset + index + 2 })
      index += strong[0].length
      continue
    }

    const emphasis = markdown.slice(index).match(/^\*([^*]+)\*/)
    if (emphasis) {
      tokens.push({ kind: "emphasis", text: emphasis[1], sourceStart: baseOffset + index + 1 })
      index += emphasis[0].length
      continue
    }

    const strike = markdown.slice(index).match(/^~~([^~]+)~~/)
    if (strike) {
      tokens.push({ kind: "strike", text: strike[1], sourceStart: baseOffset + index + 2 })
      index += strike[0].length
      continue
    }

    const code = markdown.slice(index).match(/^`([^`]+)`/)
    if (code) {
      tokens.push({ kind: "code", text: code[1], sourceStart: baseOffset + index + 1 })
      index += code[0].length
      continue
    }

    const link = markdown.slice(index).match(/^\[([^\]]+)\]\(([^)]+)\)/)
    if (link) {
      tokens.push({ kind: "link", text: link[1], href: link[2], sourceStart: baseOffset + index + 1 })
      index += link[0].length
      continue
    }

    const nextSpecial = markdown.slice(index + 1).search(/(?:\*\*|\*|~~|`|\[)/)
    const end = nextSpecial === -1 ? markdown.length : index + 1 + nextSpecial
    tokens.push({ kind: "text", text: markdown.slice(index, end), sourceStart: baseOffset + index })
    index = end
  }

  return tokens
}

function sourceSpan(text: string, sourceStart: number) {
  return `<span data-source-start="${sourceStart}" data-source-end="${sourceStart + text.length}">${escapeHtml(text)}</span>`
}

// The Rich Text editor's full re-render (which bakes fresh data-source-start/end
// attributes) is skipped while the contentEditable has focus, so it never touches the
// live DOM mid-keystroke -- otherwise every input event would clobber the cursor. That
// leaves those attributes stale as soon as the user types, so a selection made right
// after an edit (without blurring first) resolves to the pre-edit offsets. Typing plain
// text never changes the DOM's element structure, only text-node contents, so we can
// keep the attributes correct without touching a single node: re-render the same
// decoration into a detached template, and if it produced the same number of annotated
// elements in the same order, copy their fresh offsets onto the live elements in place.
function resyncWysiwygSourceOffsets(
  root: HTMLElement,
  markdown: string,
  highlights: AnchorHighlight[],
  focusedThreadId: number | null,
  focusedSuggestionId: number | null
) {
  const template = document.createElement("div")
  template.innerHTML = markdownToWysiwygHtml(markdown, highlights, focusedThreadId, focusedSuggestionId)
  const freshNodes = Array.from(template.querySelectorAll("[data-source-start][data-source-end]")) as HTMLElement[]
  const liveNodes = Array.from(root.querySelectorAll("[data-source-start][data-source-end]")) as HTMLElement[]
  if (freshNodes.length !== liveNodes.length) return false

  liveNodes.forEach((liveNode, index) => {
    liveNode.dataset.sourceStart = freshNodes[index].dataset.sourceStart
    liveNode.dataset.sourceEnd = freshNodes[index].dataset.sourceEnd
  })
  return true
}

function sourceOffsetForSelectionBoundary(root: HTMLElement, container: Node, offset: number, affinity: "start" | "end") {
  if (container.nodeType === Node.TEXT_NODE) {
    const sourceElement = sourceElementFor(container)
    if (!sourceElement) return null

    const sourceStart = Number(sourceElement.dataset.sourceStart)
    const sourceEnd = Number(sourceElement.dataset.sourceEnd)
    if (!Number.isFinite(sourceStart) || !Number.isFinite(sourceEnd)) return null

    return Math.max(sourceStart, Math.min(sourceEnd, sourceStart + offset))
  }

  if (!(container instanceof HTMLElement)) return null

  const children = Array.from(container.childNodes)
  if (affinity === "start") {
    const next = children
      .slice(offset)
      .map((child) => sourceBoundsForNode(child)?.start)
      .find((value) => value != null)
    if (next != null) return next

    const previous = children
      .slice(0, offset)
      .reverse()
      .map((child) => sourceBoundsForNode(child)?.end)
      .find((value) => value != null)
    return previous ?? sourceBoundsForNode(root)?.start ?? null
  }

  const previous = children
    .slice(0, offset)
    .reverse()
    .map((child) => sourceBoundsForNode(child)?.end)
    .find((value) => value != null)
  if (previous != null) return previous

  const next = children
    .slice(offset)
    .map((child) => sourceBoundsForNode(child)?.start)
    .find((value) => value != null)
  return next ?? sourceBoundsForNode(root)?.end ?? null
}

function sourceElementFor(node: Node) {
  const parent = node.parentElement
  return parent?.closest("[data-source-start][data-source-end]") as HTMLElement | null
}

function sourceBoundsForNode(node: Node): { start: number; end: number } | null {
  const element = node.nodeType === Node.TEXT_NODE ? sourceElementFor(node) : node instanceof HTMLElement ? node : null
  if (!element) return null

  const sourceElements = element.matches("[data-source-start][data-source-end]")
    ? [element]
    : (Array.from(element.querySelectorAll("[data-source-start][data-source-end]")) as HTMLElement[])
  const starts = sourceElements.map((sourceElement) => Number(sourceElement.dataset.sourceStart)).filter(Number.isFinite)
  const ends = sourceElements.map((sourceElement) => Number(sourceElement.dataset.sourceEnd)).filter(Number.isFinite)
  if (starts.length === 0 || ends.length === 0) return null

  return { start: Math.min(...starts), end: Math.max(...ends) }
}

function renderHighlightedHtml(
  text: string,
  highlights: AnchorHighlight[],
  baseOffset: number,
  focusedThreadId: number | null,
  focusedSuggestionId: number | null,
  context: WysiwygRenderContext
) {
  return highlightTextSegments(
    text,
    highlights
      .map((highlight) => ({
        ...highlight,
        start: highlight.start - baseOffset,
        end: highlight.end - baseOffset
      }))
      .filter((highlight) => highlight.end > 0 && highlight.start < text.length)
  )
    .map((segment) => {
      if (!segment.highlight) return sourceSpan(segment.text, baseOffset + segment.start)

      const focused = segment.highlight.threadId === focusedThreadId || segment.highlight.suggestionId === focusedSuggestionId
      if (segment.highlight.kind === "suggestion") {
        const suggestionKey = segment.highlight.id
        if (context.renderedSuggestionIds.has(suggestionKey)) return ""
        context.renderedSuggestionIds.add(suggestionKey)

        const suggestionAttrs = segment.highlight.suggestionId ? ` data-suggestion-id="${segment.highlight.suggestionId}"` : ""
        if (segment.highlight.renderMode === "block") {
          const className = focused ? "rounded-sm bg-amber-300/70 px-0.5 ring-1 ring-amber-500 dark:bg-amber-500/50" : "rounded-sm bg-surface-raised px-0.5"
          const original = segment.highlight.originalMarkdown ?? segment.text
          const diff = inlineSuggestionDiff(original, segment.highlight.proposedMarkdown || "")
          if (diff.mode === "whole") context.renderedWholeSuggestionIds.add(suggestionKey)
          return [
            `<mark class="${className}" data-anchor-highlight="${segment.highlight.id}" data-anchor-status="${escapeHtml(segment.highlight.status)}" data-block-suggestion-state="${escapeHtml(segment.highlight.suggestionState || "")}" data-inline-suggestion-state="${escapeHtml(segment.highlight.suggestionState || "")}" data-original-markdown="${escapeHtml(original)}" data-serialized-original-markdown="${escapeHtml(segment.text)}"${suggestionAttrs}>`,
            renderInlineSuggestionDiffHtml(diff, original, baseOffset + segment.highlight.start),
            "</mark>"
          ].join("")
        }

        const className = focused ? "rounded-sm bg-amber-300/70 px-0.5 ring-1 ring-amber-500 dark:bg-amber-500/50" : "rounded-sm bg-surface-raised px-0.5"
        const original = segment.highlight.originalMarkdown ?? segment.text
        const diff = inlineSuggestionDiff(original, segment.highlight.proposedMarkdown || "")
        if (diff.mode === "whole") context.renderedWholeSuggestionIds.add(suggestionKey)
        return [
          `<mark class="${className}" data-anchor-highlight="${segment.highlight.id}" data-anchor-status="${escapeHtml(segment.highlight.status)}" data-inline-suggestion-state="${escapeHtml(segment.highlight.suggestionState || "")}" data-original-markdown="${escapeHtml(original)}" data-serialized-original-markdown="${escapeHtml(segment.text)}"${suggestionAttrs}>`,
          renderInlineSuggestionDiffHtml(diff, original, baseOffset + segment.highlight.start),
          "</mark>"
        ].join("")
      }

      const className = focused
        ? "rounded-sm bg-amber-300/70 px-0.5 ring-1 ring-amber-500 dark:bg-amber-500/50"
        : "rounded-sm bg-yellow-200/80 px-0.5 dark:bg-yellow-500/30"
      const threadAttrs = segment.highlight.threadId ? ` data-thread-id="${segment.highlight.threadId}"` : ""
      const highlightedText = sourceSpan(segment.text, baseOffset + segment.start)
      return `<mark class="${className}" data-anchor-highlight="${segment.highlight.id}" data-anchor-status="${escapeHtml(segment.highlight.status)}"${threadAttrs}>${highlightedText}</mark>`
    })
    .join("")
}

function isFullyCoveredByRenderedWholeSuggestion(highlights: AnchorHighlight[], start: number, end: number, context: WysiwygRenderContext) {
  return highlights.some(
    (highlight) => highlight.kind === "suggestion" && context.renderedWholeSuggestionIds.has(highlight.id) && highlight.start <= start && highlight.end >= end
  )
}

type InlineSuggestionDiff = { mode: "fine"; parts: InlineSuggestionPart[] } | { mode: "whole"; proposed: string }

function inlineSuggestionDiff(original: string, proposed: string): InlineSuggestionDiff {
  if (shouldRenderWholeSuggestion(original, proposed)) return { mode: "whole", proposed }

  const oldTokens = tokenizeInlineDiff(original)
  const newTokens = tokenizeInlineDiff(proposed)
  if (oldTokens.length + newTokens.length > INLINE_SUGGESTION_DIFF_MAX_TOKENS) return { mode: "whole", proposed }

  const diff = tokenDiff(oldTokens, newTokens)
  const alternatingRuns = diff.filter((part) => part.kind !== "equal").length
  const commonText = diff
    .filter((part) => part.kind === "equal")
    .map((part) => part.text)
    .join("")
  const commonCoverage = commonText.length / Math.max(original.length, proposed.length, 1)
  const meaningfulCommonText = commonText.replace(/\s+/g, "")
  const commonTokens = diff
    .filter((part) => part.kind === "equal")
    .flatMap((part) => tokenizeInlineDiff(part.text))
    .filter((token) => token.trim().length > 0)
  const mostlyWeakMatches = commonTokens.length > 0 && commonTokens.filter(isWeakDiffToken).length / commonTokens.length > 0.65
  const longestCommonToken = commonTokens.reduce((longest, token) => Math.max(longest, token.trim().length), 0)
  const insufficientCommonCoverage = commonCoverage < 0.34
  const insufficientCommonText = meaningfulCommonText.length < 4
  const insufficientCommonToken = longestCommonToken < 4

  if (alternatingRuns > 4 || insufficientCommonCoverage || insufficientCommonText || insufficientCommonToken || mostlyWeakMatches) {
    return { mode: "whole", proposed }
  }

  return { mode: "fine", parts: diff }
}

function shouldRenderWholeSuggestion(original: string, proposed: string) {
  return (
    original.length + proposed.length > INLINE_SUGGESTION_DIFF_MAX_CHARS ||
    crossesMarkdownBlockBoundary(original) ||
    crossesMarkdownBlockBoundary(proposed) ||
    crossesSentenceBoundary(original) ||
    crossesSentenceBoundary(proposed)
  )
}

function crossesMarkdownBlockBoundary(value: string) {
  return /\n\s*\n/.test(value) || value.split("\n").some((line) => /^\s*(?:[-*+]|\d+[.)]|#{1,6}\s|>\s?|```|\|)/.test(line))
}

function crossesSentenceBoundary(value: string) {
  return (value.match(/[.!?](?:\s+|$)/g) ?? []).length > 1
}

function tokenDiff(oldTokens: string[], newTokens: string[]): InlineSuggestionPart[] {
  const lengths = Array.from({ length: oldTokens.length + 1 }, () => Array<number>(newTokens.length + 1).fill(0))

  for (let oldIndex = oldTokens.length - 1; oldIndex >= 0; oldIndex -= 1) {
    for (let newIndex = newTokens.length - 1; newIndex >= 0; newIndex -= 1) {
      lengths[oldIndex][newIndex] =
        oldTokens[oldIndex] === newTokens[newIndex]
          ? lengths[oldIndex + 1][newIndex + 1] + 1
          : Math.max(lengths[oldIndex + 1][newIndex], lengths[oldIndex][newIndex + 1])
    }
  }

  const parts: InlineSuggestionPart[] = []
  let oldIndex = 0
  let newIndex = 0
  while (oldIndex < oldTokens.length && newIndex < newTokens.length) {
    if (oldTokens[oldIndex] === newTokens[newIndex]) {
      pushInlineSuggestionPart(parts, "equal", oldTokens[oldIndex])
      oldIndex += 1
      newIndex += 1
    } else if (lengths[oldIndex + 1][newIndex] >= lengths[oldIndex][newIndex + 1]) {
      pushInlineSuggestionPart(parts, "delete", oldTokens[oldIndex])
      oldIndex += 1
    } else {
      pushInlineSuggestionPart(parts, "insert", newTokens[newIndex])
      newIndex += 1
    }
  }

  while (oldIndex < oldTokens.length) {
    pushInlineSuggestionPart(parts, "delete", oldTokens[oldIndex])
    oldIndex += 1
  }
  while (newIndex < newTokens.length) {
    pushInlineSuggestionPart(parts, "insert", newTokens[newIndex])
    newIndex += 1
  }

  return parts
}

function tokenizeInlineDiff(value: string) {
  return value.match(/\s+|[\p{L}\p{N}_'-]+|[^\s\p{L}\p{N}_'-]+/gu) ?? []
}

function pushInlineSuggestionPart(parts: InlineSuggestionPart[], kind: InlineSuggestionPart["kind"], text: string) {
  const previous = parts.at(-1)
  if (previous?.kind === kind) previous.text += text
  else parts.push({ kind, text })
}

function isWeakDiffToken(token: string) {
  const normalized = token.trim().toLowerCase()
  return (
    normalized.length <= 2 ||
    /^(?:the|a|an|and|or|but|to|of|in|on|for|with|by|is|are|was|were|be|as|it|this|that)$/.test(normalized) ||
    /^[^\p{L}\p{N}]+$/u.test(normalized)
  )
}

function renderInlineSuggestionDiffHtml(diff: InlineSuggestionDiff, original: string, originalStart: number) {
  if (diff.mode === "whole") {
    return [
      `<del class="block whitespace-pre-wrap text-warning decoration-warning decoration-2" data-review-original="true">${sourceSpan(original, originalStart)}</del>`,
      `<ins class="block whitespace-pre-wrap text-success no-underline" data-review-decoration="true" data-review-proposed="true">${escapeHtml(diff.proposed)}</ins>`
    ].join("")
  }

  let oldOffset = 0
  return diff.parts
    .map((part) => {
      if (part.kind === "insert")
        return `<ins class="text-success no-underline" data-review-decoration="true" data-review-proposed="true">${escapeHtml(part.text)}</ins>`

      const sourceText = sourceSpan(part.text, originalStart + oldOffset)
      oldOffset += part.text.length
      if (part.kind === "equal") return sourceText
      return `<del class="text-warning decoration-warning decoration-2" data-review-original="true">${sourceText}</del>`
    })
    .join("")
}

function textareaSelectionRect(textarea: HTMLTextAreaElement, start: number, end: number): SelectionRect {
  const rect = textarea.getBoundingClientRect()
  const textBefore = textarea.value.slice(0, Math.max(start, end))
  const lines = textBefore.split("\n")
  const lineHeight = 24
  const charWidth = 8
  return {
    left: Math.min(rect.width - 32, 16 + lines.at(-1)!.length * charWidth),
    top: Math.min(rect.height - 80, 16 + (lines.length - 1) * lineHeight - textarea.scrollTop),
    width: 0,
    containerWidth: rect.width
  }
}

function rangeSelectionRect(range: Range, container: HTMLElement | null): SelectionRect | null {
  if (!container) return null
  if (!("getBoundingClientRect" in range) || typeof range.getBoundingClientRect !== "function") return null

  const rangeRect = range.getBoundingClientRect()
  const containerRect = container.getBoundingClientRect()
  if (rangeRect.width === 0 && rangeRect.height === 0) return null

  return {
    left: rangeRect.left - containerRect.left,
    top: rangeRect.top - containerRect.top,
    width: rangeRect.width,
    containerWidth: containerRect.width
  }
}

// Shared by the editable Rich Text surface and the narrow-view read-only
// body: both render markdownToWysiwygHtml's data-source-start/end markers,
// so both can map a live DOM selection back to markdown offsets the same
// way.
function selectionRangeFromRoot(root: HTMLElement, draft: string, rectContainer: HTMLElement | null): SelectionRange {
  const range = document.getSelection()
  if (!range || range.rangeCount === 0) return emptySelection()

  const selectedRange = range.getRangeAt(0)
  if (!selectionRangeBelongsToRoot(root, selectedRange)) return emptySelection()

  const selectedText = selectedRange.toString()
  const sourceStart = sourceOffsetForSelectionBoundary(root, selectedRange.startContainer, selectedRange.startOffset, "start")
  const sourceEnd = sourceOffsetForSelectionBoundary(root, selectedRange.endContainer, selectedRange.endOffset, "end")
  if (sourceStart == null || sourceEnd == null) return emptySelection()

  const start = Math.max(0, Math.min(draft.length, sourceStart))
  const end = Math.max(start, Math.min(draft.length, sourceEnd))
  if (range.isCollapsed || start === end) return { start, end, text: "", selectedText: "", rect: null }

  return {
    start,
    end,
    text: draft.slice(start, end),
    selectedText,
    rect: rangeSelectionRect(selectedRange, rectContainer)
  }
}

function selectionRangeBelongsToRoot(root: HTMLElement, range: Range) {
  return selectionBoundaryBelongsToRoot(root, range.startContainer) && selectionBoundaryBelongsToRoot(root, range.endContainer)
}

function selectionBoundaryBelongsToRoot(root: HTMLElement, node: Node) {
  return node === root || root.contains(node)
}
