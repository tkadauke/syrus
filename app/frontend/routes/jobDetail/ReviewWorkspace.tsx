import { keepPreviousData, useQuery } from "@tanstack/react-query"
import type { ReactNode, KeyboardEvent as ReactKeyboardEvent, MouseEvent as ReactMouseEvent, RefObject } from "react"
import { useEffect, useId, useMemo, useRef, useState } from "react"
import { createPortal } from "react-dom"
import { Button } from "../../components/Button"
import { DocumentPreviewModal } from "../../components/DocumentPreviewModal"
import { GearIcon } from "../../components/GearIcon"
import { SectionHeading } from "../../components/Heading"
import { ArtifactBody } from "../../components/artifacts/TypedArtifactPanel"
import type { TypedArtifact } from "../../api/artifacts"
import type { TFunction } from "i18next"
import { Markdown } from "../../lib/Markdown"
import { errorMessage } from "../../lib/errorMessage"
import { endMarker, startMarker, useMarkedRender } from "../../lib/performanceMarkers"
import { apiRequestTrace } from "../../lib/performanceTrace"
import { getRecentApiRequests, scrubApiRequestPath } from "../../api/client"
import { useT } from "../../hooks/useT"
import {
  fetchJobSourceDiff,
  fetchJobSourceFileContent,
  fetchJobSourceFileDiff,
  fetchDiffReviewVersions,
  jobSourceFileDiffDownloadUrl,
  fetchDiffReviewVersion,
  type DiffReviewAnnotationsPayload,
  type DiffReviewComment,
  type DiffReviewVersion,
  type JobDetailPayload,
  type JobVisualEvidence,
  type JobWorkflow
} from "../../api/jobs"
import { DEFAULT_REVIEW_DIFF_SETTINGS, fetchReviewDiffSettings, type ReviewDiffSettings } from "../../api/reviewDiffSettings"
import { ImageDiffThumbnails, renderedFileKind } from "../../components/diff/ImageDiffThumbnails"
import {
  type FileDisclosure,
  ReviewableDiff,
  sortReviewFiles,
  diffLineMetricProvidersForReview,
  type DiffLineMetricProvider,
  type DiffLineSelection
} from "../../components/diff/ReviewableDiff"
import { useOptionalShortcut } from "../../contexts/ShortcutsContext"
import { useResizableSplitter } from "../chat/useResizableSplitter"
import { useMediaQuery } from "../dashboard/components"
import { useDiffReviewFeedback } from "./DiffReviewFeedback"
import { DiffReviewVersionSelector, canonicalReviewVersions, type DiffReviewRangeSelection } from "./DiffReviewVersionSelector"
import { ReviewDiffSettingsModal, type ReviewDiffSettingsMetricOption } from "./ReviewDiffSettingsModal"
import { activeDiffMetricGutterId, coverageDiffLineMetricProviders, metricCandidateFromProvider, useReviewDiffSettingsMutation } from "./reviewDiffMetrics"
import { PanelMessage } from "./components"
import { staleRangeErrorMessage } from "./staleRangeError"
import { stepArtifactAdversarialReview, stepArtifactSecurityReview, stepArtifactTestPlan, stepArtifactVisualReview } from "./stepArtifacts"
import { Section, Select, Surface, SURFACE_CLIP_ROUNDED_CLASS, surfaceClasses } from "../../components/ui"

type ReviewAnnotationFocusDetail = {
  annotationId?: string
  line?: number
  path?: string
  side?: "old" | "new"
}

type ReviewAnnotationHighlightDetail = {
  annotationId?: string | null
}

type DiffMetricCandidate = ReviewDiffSettingsMetricOption

const SURFACE = "job_review_workspace"
const REVIEW_COMMENT_SURFACES = [SURFACE, "job_source_diff"]
const REVIEW_COMMENTS_WIDTH_KEY = "syrus.review.comments.width"
const REVIEW_COMMENTS_COLLAPSED_KEY = "syrus.review.comments.collapsed"
const REVIEW_COMMENTS_DEFAULT_WIDTH = 384
const REVIEW_COMMENTS_MIN_WIDTH = 288
const REVIEW_COMMENTS_MAX_WIDTH = 640
const REVIEW_COMMENTS_SNAP_CLOSED_WIDTH = 224
const REVIEW_COMMENTS_REOPEN_WIDTH = 256
const REVIEW_COMMENTS_RAIL_WIDTH = 48
const REVIEW_COMMENTS_PEEK_OPEN_DELAY_MS = 350
const REVIEW_COMMENTS_PEEK_CLOSE_DELAY_MS = 150
const REVIEW_COMMENTS_SPLITTER_CLASS =
  "group relative z-10 hidden h-screen w-4 shrink-0 cursor-col-resize outline-none transition-colors hover:bg-brand/5 focus-visible:bg-brand/10 lg:sticky lg:top-0 lg:block"
const REVIEW_COMMENTS_SPLITTER_GRIP_CLASS = "absolute left-1/2 top-1/2 h-10 w-1 -translate-x-1/2 -translate-y-1/2 rounded-full bg-text-muted transition-opacity"
const REVIEW_COMMENTS_RAIL_CLASS = "hidden h-screen w-12 shrink-0 border-l border-border bg-surface px-1.5 py-3 lg:block"
const SOURCE_DIFF_API_PATH = "/api/v1/app/jobs/:id/source_diff"

export async function fetchProfiledSourceDiff(jobId: string, search = "") {
  const marker = startMarker("diff_review.fetch_source_diff", { metadata: { job_id: Number(jobId), request_kind: search ? "range" : "current" } })
  const startedAt = performance.now()
  try {
    const data = await fetchJobSourceDiff(jobId, search)
    const requestPath = scrubApiRequestPath(`/api/v1/app/jobs/${jobId}/source_diff${search}`)
    const recentRequest = [...getRecentApiRequests()].reverse().find((request) => request.path === requestPath)
    const meta = recentRequest ? { ...recentRequest, path: SOURCE_DIFF_API_PATH } : null
    const patchCharacters = data.files.reduce((sum, file) => sum + (file.patch?.length ?? file.patch_bytes ?? 0), 0)
    const changedLines = data.files.reduce((sum, file) => sum + file.additions + file.deletions, 0)
    const totalDuration = performance.now() - startedAt
    const request = apiRequestTrace("source_diff", meta)
    endMarker(marker, {
      apiRequests: request ? [request] : [],
      metadata: {
        changed_line_count: Math.min(changedLines, 1_000_000),
        file_count: Math.min(data.files.length, 10_000),
        patch_character_count: Math.min(patchCharacters, 10_000_000),
        truncated: data.truncated
      },
      spans: [
        { name: "api_transport", duration_ms: meta?.durationMs ?? totalDuration },
        {
          name: "payload_parse_prepare",
          duration_ms: Math.max(0, totalDuration - (meta?.durationMs ?? totalDuration)),
          started_at_ms: meta?.durationMs ?? totalDuration
        }
      ]
    })
    return data
  } catch (error) {
    endMarker(marker, { metadata: { error: true } })
    throw error
  }
}

export type ReviewViewState = {
  version: string
  comments?: DiffReviewComment[]
  paths: string[]
  selectedPath: string | null
  revealPath: (path: string, focus: (file: HTMLElement) => void) => void
  settingsStatus: "pending" | "error" | "success"
  settings: ReviewDiffSettings
  ready: boolean
}

export function ReviewWorkspace({
  commentFilter,
  disclosure,
  renderControls,
  conversationPortalTarget = null,
  diffLineMetricProviders,
  payload,
  showConversation = true,
  showEmptyVisualEvidence = false,
  visualEvidenceNavigation
}: {
  commentFilter?: (comment: DiffReviewComment) => boolean
  disclosure?: FileDisclosure
  renderControls?: (view: ReviewViewState) => ReactNode
  conversationPortalTarget?: Element | null
  diffLineMetricProviders?: DiffLineMetricProvider[]
  payload: JobDetailPayload
  showConversation?: boolean
  showEmptyVisualEvidence?: boolean
  visualEvidenceNavigation?: { direction: -1 | 1; sequence: number }
}) {
  const { t } = useT("jobs")
  const { t: commonT } = useT("common")
  const jobId = payload.job.id
  const sourceDiff = useQuery({
    queryKey: ["jobs", String(jobId), "review_source_diff"],
    queryFn: () => fetchProfiledSourceDiff(String(jobId)),
    placeholderData: keepPreviousData
  })
  const settingsQuery = useQuery({
    queryKey: ["review_diff_settings"],
    queryFn: fetchReviewDiffSettings,
    staleTime: Infinity
  })
  const versionsQuery = useQuery({
    queryKey: ["jobs", String(jobId), "diff_review_versions"],
    queryFn: () => fetchDiffReviewVersions(jobId),
    staleTime: 30_000
  })
  const reviewSettings = settingsQuery.data?.review_diff_settings ?? DEFAULT_REVIEW_DIFF_SETTINGS
  // Paint-phase (not just commit-phase) because the diff view keeps doing
  // virtualizer/Shiki work across several frames after the initial commit;
  // "paint" is a closer proxy for when the reviewer actually sees something.
  useMarkedRender("diff_review.initial_render", {
    deps: [jobId, sourceDiff.isSuccess],
    enabled: sourceDiff.isSuccess ? undefined : false,
    metadata: { total_files: sourceDiff.data?.files.length ?? 0 },
    phase: "paint"
  })
  const [selectedPath, setSelectedPath] = useState<string | null>(null)
  const [selectedVersionId, setSelectedVersionId] = useState<number | null>(null)
  const [selectedRange, setSelectedRange] = useState<{ baseSha: string; headSha: string } | null>(null)
  const [pendingCommentFocus, setPendingCommentFocus] = useState<DiffReviewComment | null>(null)
  const [highlightedReviewAnnotationId, setHighlightedReviewAnnotationId] = useState<string | null>(null)
  const [settingsOpen, setSettingsOpen] = useState(false)
  const [commentsPeekOpen, setCommentsPeekOpen] = useState(false)
  const commentsPeekOpenTimerRef = useRef<number | null>(null)
  const commentsPeekCloseTimerRef = useRef<number | null>(null)
  const isDesktopSplit = useMediaQuery("(min-width: 1024px)", true)
  const commentsSplitter = useResizableSplitter({
    widthKey: REVIEW_COMMENTS_WIDTH_KEY,
    collapsedKey: REVIEW_COMMENTS_COLLAPSED_KEY,
    initialWidth: storedReviewCommentsWidth,
    initialCollapsed: storedReviewCommentsCollapsed,
    defaultWidth: REVIEW_COMMENTS_DEFAULT_WIDTH,
    snapClosedWidth: REVIEW_COMMENTS_SNAP_CLOSED_WIDTH,
    reopenWidth: REVIEW_COMMENTS_REOPEN_WIDTH,
    resizeEdge: "start",
    clampWidth: clampReviewCommentsWidth
  })
  const versions =
    versionsQuery.data?.job_id === jobId ? versionsQuery.data.versions : sourceDiff.data?.job_id === jobId ? (sourceDiff.data.versions ?? []) : []
  const payloadVersionId = sourceDiff.data?.version?.id ?? null
  const defaultVersionId = preferredReviewVersionId(sourceDiff.data ?? null, versions)
  const rangeSearch = selectedRange ? `?${new URLSearchParams({ base: selectedRange.baseSha, head: selectedRange.headSha }).toString()}` : ""
  const rangeDiff = useQuery({
    enabled: sourceDiff.isSuccess && Boolean(selectedRange),
    queryKey: ["jobs", String(jobId), "review_source_diff_range", selectedRange?.baseSha, selectedRange?.headSha],
    queryFn: () => fetchProfiledSourceDiff(String(jobId), rangeSearch)
  })
  const activeVersionId = selectedRange ? (rangeDiff.data?.version?.id ?? null) : (selectedVersionId ?? defaultVersionId)
  const historicalVersionSelected = !selectedRange && activeVersionId != null && activeVersionId !== payloadVersionId
  const historicalVersionBelongsToJob = historicalVersionSelected && versions.some((version) => version.id === activeVersionId)
  const historicalVersion = useQuery({
    enabled: sourceDiff.isSuccess && historicalVersionBelongsToJob,
    queryKey: ["jobs", String(jobId), "diff_review_versions", activeVersionId],
    queryFn: () => fetchDiffReviewVersion(jobId, activeVersionId!)
  })
  const selectedVersion = versions.find((version) => version.id === activeVersionId) ?? sourceDiff.data?.version ?? null
  const showStepDiffFallbackNotice = sourceDiff.data?.step_diff_fallback === true && selectedVersion != null && !isAllChangesVersion(selectedVersion)
  const activeDiff = useMemo(() => {
    if (!sourceDiff.data) return null
    if (selectedRange && rangeDiff.data) return rangeDiff.data
    if (activeVersionId != null && activeVersionId !== payloadVersionId && historicalVersion.data) {
      return {
        ...sourceDiff.data,
        base_ref: historicalVersion.data.base_ref || historicalVersion.data.base_sha,
        head_ref: historicalVersion.data.head_ref || historicalVersion.data.head_sha,
        base_sha: historicalVersion.data.base_sha,
        head_sha: historicalVersion.data.head_sha,
        files: historicalVersion.data.files,
        truncated: historicalVersion.data.truncated,
        diff_error: historicalVersion.data.diff_error,
        review_annotations: historicalVersion.data.review_annotations ?? EMPTY_REVIEW_ANNOTATIONS,
        coverage_annotations: historicalVersion.data.coverage_annotations ?? {},
        version: historicalVersion.data
      }
    }
    return sourceDiff.data
  }, [activeVersionId, historicalVersion.data, payloadVersionId, rangeDiff.data, selectedRange, sourceDiff.data])
  const activeReviewAnnotations = activeDiff?.review_annotations ?? EMPTY_REVIEW_ANNOTATIONS
  const activeBaseContentRef = activeDiff?.base_sha ?? activeDiff?.base_ref ?? null
  const activeHeadContentRef = activeDiff?.head_sha ?? activeDiff?.head_ref ?? null
  const viewVersion = JSON.stringify([activeVersionId, activeBaseContentRef, activeHeadContentRef, selectedRange])
  const [request, setRequest] = useState<FileDisclosure["reveal"] & { version: string }>()
  const reveal =
    request &&
    request.version === viewVersion &&
    request.path === selectedPath &&
    !disclosure?.collapsed.has(request.path) &&
    activeDiff?.files.some((file) => file.path === request.path)
      ? request
      : undefined
  useEffect(() => {
    if (request && !reveal) setRequest(undefined)
  }, [request, reveal])
  const sidebarReviewAnnotationCounts =
    activeReviewAnnotations.sidebar_counts && activeReviewAnnotations.sidebar_counts.length > 0
      ? activeReviewAnnotations.sidebar_counts
      : activeReviewAnnotations.counts
  const sidebarReviewAnnotationPanels =
    activeReviewAnnotations.sidebar_panels && activeReviewAnnotations.sidebar_panels.length > 0
      ? activeReviewAnnotations.sidebar_panels
      : activeReviewAnnotations.panels
  const feedback = useDiffReviewFeedback({
    baseRef: activeDiff?.base_ref,
    diffReviewVersionId: activeVersionId,
    enabled: sourceDiff.isSuccess && Boolean(activeVersionId),
    headRef: activeDiff?.head_ref,
    includeAllVersions: true,
    jobId,
    chatFeedback: payload.feedback_history.filter((entry) => entry.kind === "chat_feedback"),
    commentSurfaces: REVIEW_COMMENT_SURFACES,
    commentFilter,
    onNavigateToFile: setSelectedPath,
    onViewCommentVersion: viewCommentVersion,
    reviewAnnotationActions: activeReviewAnnotations.actions,
    reviewAnnotationCounts: sidebarReviewAnnotationCounts,
    reviewAnnotationPanels: sidebarReviewAnnotationPanels,
    reviewFilePaths: activeDiff?.files.map((file) => file.path) ?? [],
    supportsGlobalComments: true,
    surface: SURFACE,
    versions
  })
  const reviewArtifacts = payload.review_artifacts ?? reviewArtifactSummaries(payload.workflows)
  const coverageMetricProviders = useMemo(
    () => coverageDiffLineMetricProviders(activeDiff?.coverage_annotations, commonT),
    [activeDiff?.coverage_annotations, commonT]
  )
  const diffMetricProviders = useMemo(
    () => diffLineMetricProvidersForReview(activeReviewAnnotations.counts, commonT, [...coverageMetricProviders, ...(diffLineMetricProviders ?? [])]),
    [activeReviewAnnotations.counts, commonT, coverageMetricProviders, diffLineMetricProviders]
  )
  const diffMetricCandidates = diffMetricProviders.map(metricCandidateFromProvider)
  const activeMetricGutterId = activeDiffMetricGutterId(reviewSettings.metric_gutter, diffMetricCandidates)
  const lastEnabledMetricGutterIdRef = useRef(activeMetricGutterId === "off" ? (diffMetricCandidates[0]?.id ?? "off") : activeMetricGutterId)
  const metricGutterMutation = useReviewDiffSettingsMutation(reviewSettings)
  useReviewDiffSettingsShortcuts(reviewSettings)

  useEffect(() => {
    if (activeMetricGutterId !== "off") lastEnabledMetricGutterIdRef.current = activeMetricGutterId
  }, [activeMetricGutterId])

  useEffect(() => {
    if (defaultVersionId && selectedVersionId == null) setSelectedVersionId(defaultVersionId)
  }, [defaultVersionId, selectedVersionId])

  useEffect(() => {
    if (!versionsQuery.isSuccess || selectedVersionId == null) return
    if (versions.some((version) => version.id === selectedVersionId)) return
    setSelectedRange(null)
    setSelectedVersionId(defaultVersionId)
  }, [defaultVersionId, selectedVersionId, versions, versionsQuery.isSuccess])

  useEffect(() => {
    if (!historicalVersion.isError) return
    setSelectedRange(null)
    setSelectedVersionId(payloadVersionId)
  }, [historicalVersion.isError, payloadVersionId])

  useEffect(() => {
    return () => {
      clearReviewCommentsPeekTimers(commentsPeekOpenTimerRef, commentsPeekCloseTimerRef)
    }
  }, [])

  useEffect(() => {
    if (!pendingCommentFocus || activeVersionId !== pendingCommentFocus.diff_review_version_id) return
    const commentToFocus = pendingCommentFocus
    let cancelled = false
    let frame = 0
    let attempts = 0

    function scheduleFocus() {
      frame = window.requestAnimationFrame(() => {
        if (cancelled) return
        attempts += 1

        const focused = focusPendingComment(commentToFocus)
        if (focused || attempts >= 12) {
          setPendingCommentFocus(null)
          return
        }

        scheduleFocus()
      })
    }

    scheduleFocus()
    return () => {
      cancelled = true
      window.cancelAnimationFrame(frame)
    }
  }, [activeVersionId, pendingCommentFocus])

  useEffect(() => {
    function focusReviewAnnotation(event: Event) {
      const detail = (event as CustomEvent<ReviewAnnotationFocusDetail>).detail
      if (!detail?.path) return
      setSelectedPath(detail.path)

      let frame = 0
      let attempts = 0
      const scheduleFocus = () => {
        frame = window.requestAnimationFrame(() => {
          attempts += 1
          if (focusReviewAnnotationTarget(detail) || attempts >= 12) return
          scheduleFocus()
        })
      }
      scheduleFocus()
    }

    window.addEventListener("syrus:focus-review-annotation", focusReviewAnnotation)
    return () => window.removeEventListener("syrus:focus-review-annotation", focusReviewAnnotation)
  }, [])

  useEffect(() => {
    function highlightReviewAnnotation(event: Event) {
      const detail = (event as CustomEvent<ReviewAnnotationHighlightDetail>).detail
      setHighlightedReviewAnnotationId(detail?.annotationId || null)
    }

    window.addEventListener("syrus:highlight-review-annotation", highlightReviewAnnotation)
    return () => window.removeEventListener("syrus:highlight-review-annotation", highlightReviewAnnotation)
  }, [])

  function focusPendingComment(pendingCommentFocus: DiffReviewComment) {
    if (pendingCommentFocus.anchor_kind === "review") {
      const record = document.querySelector(`[data-diff-review-comment-id="${pendingCommentFocus.id}"]`)
      record?.scrollIntoView({ block: "center" })
      return Boolean(record)
    }

    if (!pendingCommentFocus.path) return true

    const file = document.querySelector(`[data-diff-file="${CSS.escape(pendingCommentFocus.path)}"]`)
    const anchor = pendingCommentFocus.anchor_key ? file?.querySelector(`[data-diff-anchor="${CSS.escape(pendingCommentFocus.anchor_key)}"]`) : null
    ;(anchor || file)?.scrollIntoView({ block: "center" })
    return Boolean(anchor || file)
  }

  function focusReviewAnnotationTarget(detail: ReviewAnnotationFocusDetail) {
    const annotationSelector = detail.annotationId ? `[data-diff-review-annotation-ids~="${CSS.escape(detail.annotationId)}"]` : null
    const lineSelector = detail.side && detail.line ? `[data-diff-anchor="${CSS.escape(`${detail.side}:${detail.line}`)}"]` : null
    const file = document.querySelector(`[data-diff-file="${CSS.escape(detail.path ?? "")}"]`)
    const target = (annotationSelector ? file?.querySelector(annotationSelector) : null) || (lineSelector ? file?.querySelector(lineSelector) : null) || file
    target?.scrollIntoView({ block: "center" })
    return Boolean(target)
  }

  function startComment(nextSelection: DiffLineSelection) {
    feedback.onCommentLine?.(nextSelection)
    setSelectedPath(nextSelection.file.path)
  }

  function viewCommentVersion(comment: DiffReviewComment) {
    setSelectedRange(null)
    setSelectedVersionId(comment.diff_review_version_id)
    if (comment.path) setSelectedPath(comment.path)
    setPendingCommentFocus(comment)
    if (comment.anchor_kind === "review") focusPendingComment(comment)
  }

  function selectVersion(versionId: number) {
    setSelectedRange(null)
    setSelectedVersionId(versionId)
  }

  function selectRange(range: DiffReviewRangeSelection) {
    setSelectedRange({ baseSha: range.baseSha, headSha: range.headSha })
    setSelectedVersionId(range.versionId)
  }

  function openCommentsPeek() {
    clearTimer(commentsPeekCloseTimerRef)
    if (!commentsSplitter.collapsed || commentsPeekOpen) return
    clearTimer(commentsPeekOpenTimerRef)
    commentsPeekOpenTimerRef.current = window.setTimeout(() => setCommentsPeekOpen(true), REVIEW_COMMENTS_PEEK_OPEN_DELAY_MS)
  }

  function closeCommentsPeek() {
    clearTimer(commentsPeekOpenTimerRef)
    if (!commentsPeekOpen) return
    clearTimer(commentsPeekCloseTimerRef)
    commentsPeekCloseTimerRef.current = window.setTimeout(() => setCommentsPeekOpen(false), REVIEW_COMMENTS_PEEK_CLOSE_DELAY_MS)
  }

  if (sourceDiff.isPending) return <PanelMessage>{t("review_loading")}</PanelMessage>
  if (sourceDiff.isError) return <PanelMessage tone="error">{errorMessage(sourceDiff.error, t("review_load_error"))}</PanelMessage>
  if (sourceDiff.data.diff_error) return <PanelMessage tone="error">{sourceDiff.data.diff_error}</PanelMessage>
  if (!activeDiff) return <PanelMessage>{t("review_loading")}</PanelMessage>
  if (historicalVersionBelongsToJob && historicalVersion.isPending) return <PanelMessage>{t("source_diff_loading")}</PanelMessage>
  if (selectedRange && rangeDiff.isPending) return <PanelMessage>{t("source_diff_loading")}</PanelMessage>
  if (selectedRange && rangeDiff.isError) {
    return (
      <div className="space-y-4">
        <Section.Root className="min-w-0 max-w-full">
          <SectionHeading>{t("review_summary_title")}</SectionHeading>
          <div className="mt-3 text-xs">
            <DiffReviewVersionSelector
              onChange={selectVersion}
              onRangeChange={selectRange}
              selectedRange={selectedRange}
              selectedVersionId={activeVersionId}
              versions={versions.length > 0 ? versions : selectedVersion ? [selectedVersion] : []}
            />
          </div>
        </Section.Root>
        <PanelMessage tone="error">{staleRangeErrorMessage(rangeDiff.error, t)}</PanelMessage>
      </div>
    )
  }
  if (activeDiff.diff_error) return <PanelMessage tone="error">{activeDiff.diff_error}</PanelMessage>

  return (
    <>
      {showStepDiffFallbackNotice ? <PanelMessage tone="muted">{t("review_step_diff_fallback_notice")}</PanelMessage> : null}
      {diffMetricCandidates.length > 0 ? (
        <ReviewMetricGutterShortcut
          activeMetricGutterId={activeMetricGutterId}
          candidates={diffMetricCandidates}
          lastEnabledMetricGutterIdRef={lastEnabledMetricGutterIdRef}
          onToggle={(metricGutter) => metricGutterMutation.mutate({ metric_gutter: metricGutter })}
        />
      ) : null}
      <div className="relative grid w-full min-w-0 max-w-full gap-4 lg:flex lg:items-start lg:gap-0">
        <div className="w-full min-w-0 max-w-full space-y-4 lg:flex-1">
          <Section.Root className="min-w-0 max-w-full">
            <div className="space-y-3">
              <div className="flex min-w-0 max-w-full items-start justify-between gap-3">
                <div className="min-w-0">
                  <SectionHeading>{t("review_summary_title")}</SectionHeading>
                  <p className="mt-1 text-sm text-gray-500 dark:text-gray-400">{t("review_version_files", { count: activeDiff.files.length })}</p>
                </div>
                <div className="flex shrink-0 flex-wrap items-center justify-end gap-2">
                  <Button
                    aria-label={t("review_settings_button")}
                    className="h-9 w-9 shrink-0"
                    onClick={() => setSettingsOpen(true)}
                    size="icon"
                    title={t("review_settings_button")}
                    variant="secondary"
                  >
                    <GearIcon />
                  </Button>
                </div>
              </div>
              {renderControls?.({
                version: viewVersion,
                comments:
                  activeVersionId && feedback.commentsQuery.isSuccess && feedback.commentsQuery.data.job_id === jobId
                    ? feedback.commentsQuery.data.comments
                    : undefined,
                paths: sortReviewFiles(activeDiff.files, reviewSettings.file_sort).map((file) => file.path),
                selectedPath,
                revealPath(path, focus) {
                  setSelectedPath(path)
                  setRequest({
                    path,
                    version: viewVersion,
                    focus(file) {
                      setRequest(undefined)
                      focus(file)
                    }
                  })
                },
                settingsStatus: settingsQuery.status,
                settings: reviewSettings,
                ready:
                  sourceDiff.data.job_id === jobId &&
                  activeDiff.job_id === jobId &&
                  !sourceDiff.isPlaceholderData &&
                  !sourceDiff.isFetching &&
                  !historicalVersion.isFetching &&
                  !historicalVersion.isError &&
                  !rangeDiff.isFetching &&
                  (!historicalVersionSelected || historicalVersionBelongsToJob)
              })}
              <div className="text-xs">
                <DiffReviewVersionSelector
                  disabled={sourceDiff.isFetching || historicalVersion.isFetching || rangeDiff.isFetching}
                  onChange={selectVersion}
                  onRangeChange={selectRange}
                  selectedRange={selectedRange}
                  selectedVersionId={activeVersionId}
                  versions={versions.length > 0 ? versions : selectedVersion ? [selectedVersion] : []}
                />
              </div>
            </div>
            {payload.summary ? (
              <Markdown className="chat-prose mt-3 text-sm text-gray-700 dark:text-gray-300" text={payload.summary.text} />
            ) : (
              <p className="mt-3 text-sm text-gray-400 dark:text-gray-500">{t("no_summary")}</p>
            )}
          </Section.Root>

          <ReviewArtifactsPanel
            payload={payload}
            reviewArtifacts={reviewArtifacts}
            selectedRange={selectedRange}
            selectedVersion={selectedVersion}
            versions={versions}
          />

          <VisualEvidenceGallery
            approved={Boolean(payload.job.approved_at)}
            artifacts={payload.typed_artifacts.filter(isVisualEvidenceArtifact)}
            gallery={payload.visual_evidence}
            selectedRange={selectedRange}
            selectedVersion={selectedVersion}
            showEmptyState={showEmptyVisualEvidence}
            versions={versions}
            navigation={visualEvidenceNavigation}
          />

          {/*
          Not `overflow-hidden`: this diff viewer renders with `scroll="natural"`,
          so its file headers pin via `position: sticky` against the page itself.
          Any ancestor whose `overflow` isn't `visible` -- including `hidden` --
          becomes the nearest scroll container for that sticky descendant even
          though this panel never scrolls, which permanently unpins the headers.
          `SURFACE_CLIP_ROUNDED_CLASS` clips the diff's square corners to the
          panel's rounded corners without that side effect.
        */}
          <Section.Root className={`min-w-0 max-w-full ${SURFACE_CLIP_ROUNDED_CLASS}`} data-testid="review-diff-natural-scroll-panel" padding="none">
            <ReviewableDiff
              key={disclosure ? viewVersion : undefined}
              disclosure={disclosure && { ...disclosure, reveal }}
              changedFilesPopup={reviewSettings.file_list}
              comments={feedback.diffThreads}
              composingBody={feedback.composingBody}
              composingDiscussError={feedback.discussComposingError}
              composingDiscussPending={feedback.discussComposingPending}
              composingError={feedback.composingError}
              composingPending={feedback.composingPending}
              composingSelection={feedback.composingSelection}
              editingThreadBody={feedback.editingThreadBody}
              editingThreadError={feedback.editingThreadError}
              editingThreadId={feedback.editingThreadId}
              emptyState={
                <div className="flex h-full min-h-[20rem] items-center justify-center p-4 text-sm text-gray-400 dark:text-gray-500">
                  {t("source_no_changed_files")}
                </div>
              }
              fileCommentCounts={feedback.commentCounts}
              files={activeDiff.files}
              mode="continuous"
              onCancelComposing={feedback.onCancelComposing}
              onCancelEditThread={feedback.onCancelEditThread}
              onChangeComposingBody={feedback.onChangeComposingBody}
              onChangeEditingThreadBody={feedback.onChangeEditingThreadBody}
              onCommentLine={startComment}
              onDeleteThread={feedback.onDeleteThread}
              onDiscussComposing={feedback.onDiscussComposing}
              onLoadFileContext={activeHeadContentRef ? (file) => fetchJobSourceFileContent(jobId, activeHeadContentRef, file.path) : undefined}
              onLoadFileDiff={
                activeDiff.base_sha && activeDiff.head_sha
                  ? (file) => fetchJobSourceFileDiff(jobId, activeDiff.base_sha!, activeDiff.head_sha!, file.path, file.previous_path)
                  : undefined
              }
              fileDiffDownloadUrl={
                activeDiff.base_sha && activeDiff.head_sha
                  ? (file) => jobSourceFileDiffDownloadUrl(jobId, activeDiff.base_sha!, activeDiff.head_sha!, file.path, file.previous_path)
                  : undefined
              }
              onSaveComposing={feedback.onSaveComposing}
              onSaveEditThread={feedback.onSaveEditThread}
              onSelectFile={setSelectedPath}
              onStartEditThread={feedback.onStartEditThread}
              renderImageDiff={(file) => (
                <ImageDiffThumbnails
                  baseRef={activeBaseContentRef}
                  file={file}
                  headRef={activeHeadContentRef}
                  jobId={jobId}
                  kind={renderedFileKind(file)}
                  loadContents={
                    renderedFileKind(file) === "markdown"
                      ? async () => {
                          const [before, after] = await Promise.all([
                            file.status === "added" || !activeBaseContentRef
                              ? Promise.resolve(null)
                              : fetchJobSourceFileContent(jobId, activeBaseContentRef, file.path).catch(() => null),
                            file.status === "removed" || !activeHeadContentRef
                              ? Promise.resolve(null)
                              : fetchJobSourceFileContent(jobId, activeHeadContentRef, file.path).catch(() => null)
                          ])
                          return { before, after }
                        }
                      : undefined
                  }
                />
              )}
              reviewSettings={reviewSettings}
              reviewAnnotations={activeReviewAnnotations.annotations}
              reviewAnnotationCounts={activeReviewAnnotations.counts}
              reviewAnnotationRanges={activeReviewAnnotations.ranges}
              highlightedReviewAnnotationId={highlightedReviewAnnotationId}
              activeDiffLineMetricProviderId={activeMetricGutterId}
              diffLineMetricProviders={diffMetricProviders}
              scroll="natural"
              selectedPath={selectedPath}
              showFileHeaders
              unavailableState={t("source_diff_not_available")}
            />
          </Section.Root>
        </div>
        {showConversation && isDesktopSplit ? (
          <ReviewCommentsSplitterHandle
            collapsed={commentsSplitter.collapsed}
            label={t("review_comments_splitter_label")}
            maxWidth={REVIEW_COMMENTS_MAX_WIDTH}
            onClick={() => {
              commentsSplitter.toggleCollapsed()
              setCommentsPeekOpen(false)
            }}
            onKeyDown={(event) => {
              commentsSplitter.resizeWithKeyboard(event)
              setCommentsPeekOpen(false)
            }}
            onMouseDown={commentsSplitter.beginResize}
            valueNow={commentsSplitter.collapsed ? 0 : commentsSplitter.width}
          />
        ) : null}
        {showConversation ? (
          <div
            className={`${isDesktopSplit && commentsSplitter.collapsed ? "hidden" : ""} min-w-0 max-w-full lg:sticky lg:top-0 lg:h-screen lg:shrink-0 lg:overflow-y-auto`}
            data-testid="review-comments-panel"
            style={isDesktopSplit ? { width: `${commentsSplitter.width}px` } : undefined}
          >
            {isDesktopSplit && commentsSplitter.collapsed ? null : feedback.panel}
          </div>
        ) : null}
        {showConversation && isDesktopSplit && commentsSplitter.collapsed ? (
          <ReviewCommentsCollapsedRail
            label={t("review_comments_collapsed_aria")}
            onMouseEnter={openCommentsPeek}
            onMouseLeave={closeCommentsPeek}
            summaries={feedback.versionSummaries}
          />
        ) : null}
        {showConversation && isDesktopSplit && commentsSplitter.collapsed && commentsPeekOpen ? (
          <div
            className="absolute top-0 z-30 h-screen min-w-0 overflow-y-auto shadow-2xl"
            data-testid="review-comments-peek"
            onMouseEnter={openCommentsPeek}
            onMouseLeave={closeCommentsPeek}
            style={{ right: `${REVIEW_COMMENTS_RAIL_WIDTH}px`, width: `${commentsSplitter.width}px` }}
          >
            {feedback.panel}
          </div>
        ) : null}
        {!showConversation && conversationPortalTarget ? createPortal(feedback.panel, conversationPortalTarget) : null}
        {settingsOpen ? (
          <ReviewDiffSettingsModal
            initialSettings={{ ...reviewSettings, metric_gutter: activeMetricGutterId }}
            metricGutterOptions={diffMetricCandidates}
            onClose={() => setSettingsOpen(false)}
          />
        ) : null}
      </div>
    </>
  )
}

export function VisualEvidenceGallery({
  approved,
  artifacts = [],
  gallery,
  selectedRange = null,
  selectedVersion = null,
  showEmptyState = false,
  versions = [],
  navigation
}: {
  approved: boolean
  artifacts?: TypedArtifact[]
  gallery: JobDetailPayload["visual_evidence"]
  selectedRange?: { baseSha: string; headSha: string } | null
  selectedVersion?: DiffReviewVersion | null
  showEmptyState?: boolean
  versions?: DiffReviewVersion[]
  navigation?: { direction: -1 | 1; sequence: number }
}) {
  const { t } = useT("jobs")
  const [showAll, setShowAll] = useState(false)
  const [previewIndex, setPreviewIndex] = useState<number | null>(null)
  const evidence = gallery || { captured_count: 0, submitted_count: 0, screenshots: [] }
  const submitted = evidence.screenshots.filter((screenshot) => screenshot.status === "submitted")
  const screenshots = showAll ? evidence.screenshots : submitted
  const movePreview = (direction: -1 | 1) => {
    if (screenshots.length === 0) return
    setPreviewIndex((current) => {
      const startingIndex = current == null ? (direction === 1 ? -1 : 0) : current
      return (startingIndex + direction + screenshots.length) % screenshots.length
    })
  }
  useEffect(() => {
    if (!navigation || screenshots.length === 0) return
    movePreview(navigation.direction)
    // The navigation sequence is the external command signal; screenshot
    // count supplies the wrap boundary.
  }, [navigation, screenshots.length])
  const preview = previewIndex == null ? null : screenshots[previewIndex]

  const typedArtifacts = artifacts.filter((artifact) => !isRepresentedByGalleryEvidence(artifact, submitted))

  if (evidence.captured_count === 0 && typedArtifacts.length === 0) {
    if (!showEmptyState) return null
    return (
      <Section.Root className="min-w-0 max-w-full">
        <SectionHeading>{t("visual_evidence_title")}</SectionHeading>
        <p className="mt-3 text-sm text-text-muted">{t("visual_evidence_none")}</p>
      </Section.Root>
    )
  }

  return (
    <Section.Root className="min-w-0 max-w-full">
      <div className="flex min-w-0 max-w-full flex-wrap items-start justify-between gap-3">
        <div className="min-w-0 max-w-full">
          <SectionHeading>{t("visual_evidence_title")}</SectionHeading>
          {evidence.captured_count > 0 ? (
            <p className="mt-1 text-sm text-text-muted">
              {t("visual_evidence_counts", { submitted: evidence.submitted_count, captured: evidence.captured_count })}
              {approved && evidence.submitted_count > 0 ? ` · ${t("visual_evidence_approved_with_evidence")}` : null}
            </p>
          ) : null}
        </div>
        {evidence.captured_count > evidence.submitted_count ? (
          <Button onClick={() => setShowAll((value) => !value)} size="sm" variant="secondary">
            {showAll ? t("visual_evidence_show_submitted") : t("visual_evidence_show_captured")}
          </Button>
        ) : null}
      </div>
      {submitted.length === 0 && !showAll ? (
        evidence.captured_count > 0 ? (
          <p className="mt-3 text-sm text-text-muted">
            {t(approved ? "visual_evidence_approved_without_curated" : "visual_evidence_none_submitted")}{" "}
            <button className="font-medium text-brand underline" onClick={() => setShowAll(true)} type="button">
              {t("visual_evidence_view_captured")}
            </button>
          </p>
        ) : null
      ) : (
        <div className="mt-4 grid min-w-0 max-w-full gap-4 sm:grid-cols-2">
          {screenshots.map((screenshot) => {
            const pageLabel = screenshot.page?.title || screenshot.page?.path || t("visual_evidence_unknown_page")
            const viewport = screenshot.viewport?.width && screenshot.viewport?.height ? `${screenshot.viewport.width}×${screenshot.viewport.height}` : null
            return (
              <figure className={`${surfaceClasses("panel", "sm")} w-full min-w-0 max-w-lg`} key={screenshot.id}>
                <button className="flex w-full cursor-zoom-in justify-center" onClick={() => setPreviewIndex(screenshots.indexOf(screenshot))} type="button">
                  <img
                    alt={pageLabel}
                    className="max-h-72 max-w-full rounded-md border border-border object-contain"
                    loading="lazy"
                    src={screenshot.thumbnail_url}
                  />
                </button>
                <figcaption className="mt-2 min-w-0 max-w-full space-y-1 text-xs text-text-muted">
                  <p className="break-words font-medium text-text-primary">{pageLabel}</p>
                  <p>
                    {t("visual_evidence_metadata", {
                      sequence: screenshot.sequence,
                      viewport: viewport || t("visual_evidence_unknown_viewport"),
                      timestamp: new Date(screenshot.captured_at).toLocaleString()
                    })}
                  </p>
                  {screenshot.submission_failed ? <p className="font-medium text-danger">{t("visual_evidence_submission_failed")}</p> : null}
                </figcaption>
              </figure>
            )
          })}
        </div>
      )}
      {typedArtifacts.length > 0 ? (
        <div className="mt-4">
          <VersionedArtifactsList artifacts={typedArtifacts} selectedRange={selectedRange} selectedVersion={selectedVersion} versions={versions} />
        </div>
      ) : null}
      {preview ? (
        <DocumentPreviewModal
          key={preview.id}
          file={{
            contentType: "image/png",
            rawUrl: preview.original_url,
            title: preview.page?.title || preview.page?.path || t("visual_evidence_unknown_page")
          }}
          footerActions={
            <div aria-label={t("visual_evidence_navigation")} className="flex gap-2">
              <Button onClick={() => movePreview(-1)} size="sm" variant="secondary">
                {t("visual_evidence_previous")}
              </Button>
              <Button onClick={() => movePreview(1)} size="sm" variant="secondary">
                {t("visual_evidence_next")}
              </Button>
            </div>
          }
          onClose={() => setPreviewIndex(null)}
        />
      ) : null}
    </Section.Root>
  )
}

const EMPTY_REVIEW_ANNOTATIONS: DiffReviewAnnotationsPayload = {
  annotations: {},
  ranges: {},
  panels: [],
  sidebar_panels: [],
  actions: [],
  counts: [],
  sidebar_counts: []
}

function ReviewCommentsSplitterHandle({
  collapsed,
  label,
  maxWidth,
  valueNow,
  onClick,
  onKeyDown,
  onMouseDown
}: {
  collapsed: boolean
  label: string
  maxWidth: number
  valueNow: number
  onClick: () => void
  onKeyDown: (event: ReactKeyboardEvent<HTMLDivElement>) => void
  onMouseDown: (event: ReactMouseEvent<HTMLDivElement>) => void
}) {
  return (
    <div
      aria-label={label}
      aria-orientation="vertical"
      aria-valuemax={maxWidth}
      aria-valuemin={0}
      aria-valuenow={valueNow}
      className={REVIEW_COMMENTS_SPLITTER_CLASS}
      onClick={onClick}
      onKeyDown={onKeyDown}
      onMouseDown={onMouseDown}
      role="separator"
      tabIndex={0}
      title={label}
    >
      <span className="absolute left-1/2 top-0 h-full -translate-x-1/2 border-l border-border" />
      <span
        className={`${REVIEW_COMMENTS_SPLITTER_GRIP_CLASS} ${collapsed ? "opacity-70" : "opacity-0 group-hover:opacity-70 group-focus-visible:opacity-80"}`}
      />
    </div>
  )
}

function ReviewCommentsCollapsedRail({
  label,
  onMouseEnter,
  onMouseLeave,
  summaries
}: {
  label: string
  onMouseEnter: () => void
  onMouseLeave: () => void
  summaries: { count: number; label: string; marker: string; versionId: number }[]
}) {
  return (
    <aside aria-label={label} className={REVIEW_COMMENTS_RAIL_CLASS} data-testid="review-comments-rail" onMouseEnter={onMouseEnter} onMouseLeave={onMouseLeave}>
      <div className="flex flex-col items-center gap-3">
        <CommentIcon />
        <div className="flex w-full flex-col items-center gap-2">
          {summaries.map((summary) => (
            <div
              className="flex w-full flex-col items-center gap-1"
              data-testid="review-comments-rail-version"
              key={summary.versionId}
              title={`${summary.label}: ${summary.count}`}
            >
              <span className="max-w-full truncate text-[11px] font-semibold text-gray-700 dark:text-gray-300">{summary.marker}</span>
              <span className="min-w-5 rounded-full bg-brand px-1.5 py-0.5 text-center text-[11px] font-semibold leading-none text-white">{summary.count}</span>
            </div>
          ))}
        </div>
      </div>
    </aside>
  )
}

function CommentIcon() {
  return (
    <svg
      aria-hidden="true"
      className="h-5 w-5 text-gray-500 dark:text-gray-400"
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

function storedReviewCommentsCollapsed(): boolean {
  try {
    return window.localStorage.getItem(REVIEW_COMMENTS_COLLAPSED_KEY) === "true"
  } catch (_error) {
    return false
  }
}

function storedReviewCommentsWidth() {
  try {
    return clampReviewCommentsWidth(Number.parseInt(window.localStorage.getItem(REVIEW_COMMENTS_WIDTH_KEY) || "", 10) || REVIEW_COMMENTS_DEFAULT_WIDTH)
  } catch (_error) {
    return REVIEW_COMMENTS_DEFAULT_WIDTH
  }
}

function clampReviewCommentsWidth(width: number) {
  return Math.min(Math.max(width, REVIEW_COMMENTS_MIN_WIDTH), REVIEW_COMMENTS_MAX_WIDTH)
}

function clearReviewCommentsPeekTimers(openTimerRef: { current: number | null }, closeTimerRef: { current: number | null }) {
  clearTimer(openTimerRef)
  clearTimer(closeTimerRef)
}

function clearTimer(timerRef: { current: number | null }) {
  if (timerRef.current == null) return
  window.clearTimeout(timerRef.current)
  timerRef.current = null
}

const REVIEW_SHORTCUT_GROUP_ORDER = 2

function useReviewDiffSettingsShortcuts(reviewSettings: ReviewDiffSettings) {
  const { t } = useT("jobs")
  const shortcutGroup = t("review_shortcuts_group")
  const mutation = useReviewDiffSettingsMutation(reviewSettings)

  function updateSetting<Key extends keyof ReviewDiffSettings>(key: Key, value: ReviewDiffSettings[Key]) {
    mutation.mutate({ [key]: value } as Partial<ReviewDiffSettings>)
  }

  useOptionalShortcut(
    "alt+shift+w",
    () => {
      updateSetting("line_wrapping", reviewSettings.line_wrapping === "wrap" ? "scroll" : "wrap")
    },
    {
      description: t("review_shortcut_toggle_wrapping"),
      group: shortcutGroup,
      groupOrder: REVIEW_SHORTCUT_GROUP_ORDER
    }
  )
  useOptionalShortcut(
    "alt+shift+v",
    () => {
      updateSetting("desktop_view", reviewSettings.desktop_view === "unified" ? "split" : "unified")
    },
    {
      description: t("review_shortcut_cycle_view"),
      group: shortcutGroup,
      groupOrder: REVIEW_SHORTCUT_GROUP_ORDER
    }
  )
  useOptionalShortcut(
    "alt+shift+h",
    () => {
      updateSetting("syntax_highlighting", !reviewSettings.syntax_highlighting)
    },
    {
      description: t("review_shortcut_toggle_syntax"),
      group: shortcutGroup,
      groupOrder: REVIEW_SHORTCUT_GROUP_ORDER
    }
  )
  useOptionalShortcut(
    "alt+shift+s",
    () => {
      updateSetting("whitespace", reviewSettings.whitespace === "show" ? "trim_trailing" : "show")
    },
    {
      description: t("review_shortcut_cycle_whitespace"),
      group: shortcutGroup,
      groupOrder: REVIEW_SHORTCUT_GROUP_ORDER
    }
  )
}

function ReviewMetricGutterShortcut({
  activeMetricGutterId,
  candidates,
  lastEnabledMetricGutterIdRef,
  onToggle
}: {
  activeMetricGutterId: string
  candidates: DiffMetricCandidate[]
  lastEnabledMetricGutterIdRef: RefObject<string>
  onToggle: (metricGutter: string) => void
}) {
  const { t } = useT("jobs")
  const shortcutGroup = t("review_shortcuts_group")
  useOptionalShortcut(
    "alt+shift+g",
    () => {
      const fallbackCandidate = candidates[0]!.id
      const rememberedMetricGutterId = lastEnabledMetricGutterIdRef.current
      const lastEnabledMetricGutterId =
        rememberedMetricGutterId && candidates.some((candidate) => candidate.id === rememberedMetricGutterId) ? rememberedMetricGutterId : fallbackCandidate
      onToggle(activeMetricGutterId === "off" ? lastEnabledMetricGutterId : "off")
    },
    {
      description: t("review_shortcut_toggle_metric_gutter"),
      group: shortcutGroup,
      groupOrder: REVIEW_SHORTCUT_GROUP_ORDER
    }
  )
  return null
}

function preferredReviewVersionId(
  payload: { base_sha?: string | null; head_sha?: string | null; version?: DiffReviewVersion | null } | null,
  versions: DiffReviewVersion[]
) {
  const payloadVersion = payload?.version ?? null
  const canonicalVersions = canonicalReviewVersions(versions)
  const allChangesVersion = canonicalVersions.find(isAllChangesVersion)
  if (allChangesVersion) return allChangesVersion.id
  if (payloadVersion && payloadVersion.base_sha === payload?.base_sha && payloadVersion.head_sha === payload?.head_sha) {
    return payloadVersion.id
  }
  return payloadVersion?.id ?? canonicalVersions[0]?.id ?? versions[versions.length - 1]?.id ?? null
}

function isAllChangesVersion(version: DiffReviewVersion) {
  return version.reason === "source_diff" || version.metadata?.range_kind === "all_changes"
}

function ReviewArtifactsPanel({
  payload,
  reviewArtifacts,
  selectedRange,
  selectedVersion,
  versions
}: {
  payload: JobDetailPayload
  reviewArtifacts: string[]
  selectedRange: { baseSha: string; headSha: string } | null
  selectedVersion: DiffReviewVersion | null
  versions: DiffReviewVersion[]
}) {
  const { t } = useT("jobs")
  const [expanded, setExpanded] = useState(false)
  const typedArtifacts = payload.typed_artifacts.filter((artifact) => !isVisualEvidenceArtifact(artifact))
  const hasArtifacts = Boolean(payload.test_plan) || reviewArtifacts.length > 0 || typedArtifacts.length > 0

  return (
    <Section.Root className="min-w-0 max-w-full">
      <div className="flex min-w-0 max-w-full flex-wrap items-center justify-between gap-3">
        <SectionHeading>{t("review_artifacts_title")}</SectionHeading>
        {hasArtifacts ? (
          <Button onClick={() => setExpanded((value) => !value)} size="sm" variant="secondary">
            {expanded ? t("review_artifacts_hide") : t("review_artifacts_show")}
          </Button>
        ) : null}
      </div>
      {!hasArtifacts ? <p className="mt-3 text-sm text-gray-400 dark:text-gray-500">{t("section_no_artifacts")}</p> : null}
      {hasArtifacts && expanded ? (
        <div className="mt-3 min-w-0 max-w-full space-y-4">
          {payload.test_plan || reviewArtifacts.length > 0 ? (
            <div className="grid min-w-0 max-w-full gap-3 md:grid-cols-2">
              {payload.test_plan ? (
                <div className={surfaceClasses("inset", "sm", "min-w-0 overflow-x-auto")}>
                  <p className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("section_test_plan")}</p>
                  <ul className="mt-2 list-disc space-y-1 pl-4 text-sm text-gray-700 dark:text-gray-300">
                    {payload.test_plan.steps.map((step, index) => (
                      <li className="break-words" key={`${index}-${step}`}>
                        {step}
                      </li>
                    ))}
                  </ul>
                </div>
              ) : null}
              {reviewArtifacts.map((artifact) => (
                <div className={surfaceClasses("inset", "sm", "min-w-0 overflow-x-auto")} key={artifact}>
                  <p className="break-words text-sm text-gray-700 dark:text-gray-300">{artifact}</p>
                </div>
              ))}
            </div>
          ) : null}
          <VersionedArtifactsList artifacts={typedArtifacts} selectedRange={selectedRange} selectedVersion={selectedVersion} versions={versions} />
        </div>
      ) : null}
    </Section.Root>
  )
}

// Any typed artifact with a visual renderer is visual evidence, regardless of
// its type name.
function isVisualEvidenceArtifact(artifact: TypedArtifact) {
  return artifact.renderer_type === "image_diff" || artifact.renderer_type === "before_after_visual_diff"
}

// A submitted image artifact is also stored as a promoted gallery record. It
// is the same capture when it came from the same run and describes the same page.
function isRepresentedByGalleryEvidence(artifact: TypedArtifact, submitted: JobVisualEvidence[]) {
  if (artifact.renderer_type !== "image_diff") return false
  const payload = (artifact.payload || {}) as { run_id?: number; page?: { path?: string; title?: string } | null }
  const runId = artifact.run_id ?? payload.run_id
  if (runId == null) return false
  return submitted.some((item) => {
    if (item.run_id !== runId) return false
    const page = payload.page
    if (!page && !item.page) return true
    if (!page || !item.page) return false
    return (page.path || "") === (item.page.path || "") && (page.title || "") === (item.page.title || "")
  })
}

// An artifact has usable provenance when it can be compared against the
// selected diff review version/range at all — either a direct
// diff_review_version_id match, or a head_sha to compare against the
// version/range's own head_sha. Artifacts submitted before this provenance
// existed (or from a step that never resolved a diff review version) have
// neither, and must never be silently hidden — they're always shown, just
// under an honest "unversioned" label instead of pretending they belong to
// whatever version happens to be selected.
function hasArtifactProvenance(artifact: TypedArtifact) {
  return artifact.diff_review_version_id != null || Boolean(artifact.head_sha)
}

function artifactMatchesSelection(
  artifact: TypedArtifact,
  selectedVersion: DiffReviewVersion | null,
  selectedRange: { baseSha: string; headSha: string } | null
) {
  if (selectedRange) return artifact.head_sha === selectedRange.headSha
  if (!selectedVersion) return true
  if (isAllChangesVersion(selectedVersion)) return true
  if (artifact.diff_review_version_id != null) return artifact.diff_review_version_id === selectedVersion.id
  return artifact.head_sha === selectedVersion.head_sha
}

function VersionedArtifactsList({
  artifacts,
  selectedRange,
  selectedVersion,
  versions
}: {
  artifacts: TypedArtifact[]
  selectedRange: { baseSha: string; headSha: string } | null
  selectedVersion: DiffReviewVersion | null
  versions: DiffReviewVersion[]
}) {
  const { t } = useT("jobs")
  if (artifacts.length === 0) return null

  const matching: TypedArtifact[] = []
  const unversioned: TypedArtifact[] = []
  for (const artifact of artifacts) {
    if (!hasArtifactProvenance(artifact)) {
      unversioned.push(artifact)
    } else if (artifactMatchesSelection(artifact, selectedVersion, selectedRange)) {
      matching.push(artifact)
    }
  }
  const displayed = [...matching, ...unversioned].sort(compareArtifactsNewestFirst)

  if (displayed.length === 0) return <p className="text-sm text-text-muted">{t("review_artifacts_no_version_match")}</p>

  const selectionScopeKey = artifactSelectionScopeKey(selectedVersion, selectedRange)

  return <ArtifactVersionSelector artifacts={displayed} selectionScopeKey={selectionScopeKey} versions={versions} />
}

function ArtifactVersionSelector({
  artifacts,
  selectionScopeKey,
  versions
}: {
  artifacts: TypedArtifact[]
  selectionScopeKey: string
  versions: DiffReviewVersion[]
}) {
  const { t } = useT("jobs")
  const selectorId = useId()
  const [selectedKey, setSelectedKey] = useState<string | null>(null)
  const [selectedScopeKey, setSelectedScopeKey] = useState(selectionScopeKey)
  const artifactEntries = useMemo(() => artifacts.map((artifact, index) => ({ artifact, key: artifactKey(artifact, index) })), [artifacts])
  const defaultEntry = artifactEntries[0] || null
  const selectedEntry = selectedScopeKey === selectionScopeKey ? artifactEntries.find((entry) => entry.key === selectedKey) || defaultEntry : defaultEntry

  useEffect(() => {
    if (!defaultEntry) return
    if (selectedScopeKey !== selectionScopeKey || !artifactEntries.some((entry) => entry.key === selectedKey)) {
      setSelectedKey(defaultEntry.key)
      setSelectedScopeKey(selectionScopeKey)
    }
  }, [artifactEntries, defaultEntry, selectedKey, selectedScopeKey, selectionScopeKey])

  if (!selectedEntry) return null

  if (artifactEntries.length === 1) {
    return <ReviewArtifactCard artifact={selectedEntry.artifact} versions={versions} />
  }

  return (
    <div className="min-w-0 space-y-3">
      <div className="max-w-xl min-w-0 space-y-1">
        <label className="block text-xs font-medium uppercase text-gray-500 dark:text-gray-400" htmlFor={selectorId}>
          {t("review_artifacts_selector_label")}
        </label>
        <Select
          className="min-w-0 shadow-sm"
          id={selectorId}
          onChange={(event) => {
            setSelectedKey(event.target.value)
            setSelectedScopeKey(selectionScopeKey)
          }}
          value={selectedEntry.key}
        >
          {artifactEntries.map(({ artifact, key }) => (
            <option key={key} value={key}>
              {artifactOptionLabel(t, artifact)}
            </option>
          ))}
        </Select>
      </div>
      <ReviewArtifactCard artifact={selectedEntry.artifact} versions={versions} />
    </div>
  )
}

function ReviewArtifactCard({ artifact, versions }: { artifact: TypedArtifact; versions: DiffReviewVersion[] }) {
  return (
    <Surface className="min-w-0 overflow-hidden" padding="none" variant="panel">
      <div className="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1 border-b border-border px-4 py-2">
        <span className="min-w-0 break-words font-semibold text-text-primary">{artifact.title}</span>
        <span className="min-w-0 break-all text-xs text-text-muted">{artifact.type}</span>
      </div>
      <div className="border-b border-border px-4 py-1.5">
        <ArtifactProvenance artifact={artifact} versions={versions} />
      </div>
      <div className="overflow-x-auto p-4">
        <ArtifactBody artifact={artifact} />
      </div>
    </Surface>
  )
}

function artifactKey(artifact: TypedArtifact, index: number) {
  return [artifact.type, artifact.workflow_id ?? "x", artifact.run_id ?? "x", artifact.step_id ?? "x", artifact.created_at ?? "x", index].join("-")
}

function artifactSelectionScopeKey(selectedVersion: DiffReviewVersion | null, selectedRange: { baseSha: string; headSha: string } | null) {
  if (selectedRange) return ["range", selectedRange.baseSha, selectedRange.headSha].join(":")
  return ["version", selectedVersion?.id ?? "latest", selectedVersion?.head_sha ?? "x"].join(":")
}

function compareArtifactsNewestFirst(a: TypedArtifact, b: TypedArtifact) {
  return (
    timestampForArtifact(b) - timestampForArtifact(a) ||
    (b.workflow_id ?? 0) - (a.workflow_id ?? 0) ||
    (b.run_id ?? 0) - (a.run_id ?? 0) ||
    (b.step_id ?? 0) - (a.step_id ?? 0) ||
    b.title.localeCompare(a.title) ||
    b.type.localeCompare(a.type)
  )
}

function timestampForArtifact(artifact: TypedArtifact) {
  const timestamp = Date.parse(artifact.created_at)
  return Number.isNaN(timestamp) ? 0 : timestamp
}

function artifactOptionLabel(t: TFunction<"jobs">, artifact: TypedArtifact) {
  return [
    artifact.title,
    artifact.type,
    hasArtifactProvenance(artifact) ? null : t("review_artifacts_unversioned"),
    ...artifactProvenanceParts(t, artifact, [])
  ]
    .filter((part): part is string => Boolean(part))
    .join(" - ")
}

function ArtifactProvenance({ artifact, versions }: { artifact: TypedArtifact; versions: DiffReviewVersion[] }) {
  const { t } = useT("jobs")

  if (!hasArtifactProvenance(artifact)) {
    return <span className="text-xs font-medium uppercase tracking-wide text-text-muted">{t("review_artifacts_unversioned")}</span>
  }

  const parts = artifactProvenanceParts(t, artifact, versions)

  return <span className="text-xs text-text-muted">{parts.join(" · ")}</span>
}

function artifactProvenanceParts(t: TFunction<"jobs">, artifact: TypedArtifact, versions: DiffReviewVersion[]) {
  const version = artifact.diff_review_version_id != null ? versions.find((candidate) => candidate.id === artifact.diff_review_version_id) : null
  const iteration = artifactIteration(artifact)
  return [
    version ? version.label || t("review_version_prefix", { version: version.version_index }) : null,
    artifact.workflow_id != null ? t("review_version_workflow", { id: artifact.workflow_id }) : null,
    artifact.run_id != null ? t("review_version_run", { id: artifact.run_id }) : null,
    artifact.trigger_kind || null,
    iteration != null ? t("review_artifacts_iteration", { number: iteration }) : null,
    artifact.created_at ? formattedArtifactTimestamp(artifact.created_at) : null,
    artifact.base_sha && artifact.head_sha ? `${shortSha(artifact.base_sha)} → ${shortSha(artifact.head_sha)}` : null
  ].filter((part): part is string => Boolean(part))
}

function formattedArtifactTimestamp(value: string) {
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return null
  return date.toLocaleString(undefined, {
    dateStyle: "medium",
    timeStyle: "short"
  })
}

function artifactIteration(artifact: TypedArtifact) {
  const payload = artifact.payload
  if (!payload || typeof payload !== "object" || !("iteration" in payload)) return null

  const value = (payload as Record<string, unknown>).iteration
  return typeof value === "number" ? value : null
}

function shortSha(sha: string) {
  return sha.slice(0, 7)
}

function reviewArtifactSummaries(workflows: JobWorkflow[]) {
  return workflows
    .flatMap((workflow) => {
      const artifacts = workflow.artifacts || {}
      const summaries: string[] = []
      const testPlan = stepArtifactTestPlan(artifacts.test_plan)
      if (testPlan?.notes) summaries.push(testPlan.notes)
      for (const iteration of stepArtifactAdversarialReview(artifacts.adversarial_review_iterations) || []) {
        summaries.push(`Adversarial review ${iteration.iteration}: ${iteration.verdict}${iteration.critique ? ` - ${iteration.critique}` : ""}`)
      }
      for (const iteration of stepArtifactSecurityReview(artifacts.security_review_iterations) || []) {
        summaries.push(`Security review ${iteration.iteration}: ${iteration.verdict}${iteration.critique ? ` - ${iteration.critique}` : ""}`)
      }
      for (const iteration of stepArtifactVisualReview(artifacts.visual_review_iterations) || []) {
        summaries.push(`Visual review ${iteration.iteration}: ${iteration.verdict} - ${iteration.critique}`)
      }
      return summaries
    })
    .slice(0, 6)
}
