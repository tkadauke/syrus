import { selectedDiffLines } from "./diffSelection"
import { useActionContext } from "../../actions/ActionScope"
import { useJobActions, downloadFile } from "./jobActions"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useMemo, useState } from "react"
import type { TFunction } from "i18next"
import { Button } from "../../components/Button"
import { errorMessage } from "../../lib/errorMessage"
import { Markdown } from "../../lib/Markdown"
import { useConfirm } from "../../hooks/useConfirm"
import { useT } from "../../hooks/useT"
import {
  jobSourceFileDiffDownloadUrl,
  createDiffReviewComment,
  deleteDiffReviewComment,
  fetchDiffReviewComments,
  replyToDiffReviewComment,
  resolveDiffReviewComment,
  startJobDiscussionChat,
  submitDiffReviewComments,
  updateDiffReviewComment,
  type DiffReviewAnnotationAction,
  type DiffReviewAnnotationCount,
  type DiffReviewAnnotationPanel,
  type DiffReviewComment,
  type DiffReviewCommentInput,
  type DiffReviewCommentAnchorKind,
  type DiffReviewVersion,
  type JobDiscussionChatMessage,
  type JobFeedbackHistoryEntry
} from "../../api/jobs"
import { DiffHunkSnippet, type DiffLineSelection, type DiffReviewThread } from "../../components/diff/ReviewableDiff"
import { parseUnifiedDiff, splitLines } from "../../components/diff/diffRendering"
import { Pill, surfaceClasses } from "../../components/ui"
import { collapsedLabel, duplicateRunIds, metadataSummary } from "./DiffReviewVersionSelector"
import { ReviewAnnotationActionButton, ReviewAnnotationCard } from "../../pluginReviewAnnotations"
import { ChatBubbleIcon } from "./JobHeader"

type DiffReviewFeedbackOptions = {
  baseSha?: string | null
  headSha?: string | null
  selectedPath?: string | null
  baseRef?: string | null
  buildContext?: (selection: DiffLineSelection) => Record<string, unknown>
  chatFeedback?: JobFeedbackHistoryEntry[]
  diffReviewVersionId?: number | null
  enabled: boolean
  headRef?: string | null
  includeAllVersions?: boolean
  jobId: number | string
  commentSurfaces?: string[]
  // Called with a comment's file path when the caller clicks "View in
  // diff". The reviewable diff itself owns navigation (including scrolling
  // a virtualized, not-currently-mounted file into view), so this should
  // route into whatever state that diff's `selectedPath` prop is bound to,
  // e.g. `setSelectedPath`.
  onNavigateToFile?: (path: string) => void
  onViewCommentVersion?: (comment: DiffReviewComment) => void
  reviewAnnotationActions?: DiffReviewAnnotationAction[]
  reviewAnnotationCounts?: DiffReviewAnnotationCount[]
  reviewAnnotationPanels?: DiffReviewAnnotationPanel[]
  reviewFilePaths?: string[]
  runId?: number | null
  supportsGlobalComments?: boolean
  surface: string
  // Full version records (job_id-scoped), used to render richer sidebar
  // section headers (see collapsedLabel/metadataSummary) than the partial
  // `diff_review_version` embedded on each comment. Callers with only a
  // single version in play (e.g. a run's own diff) can omit this -- the
  // grouping falls back to the comment's embedded version.
  versions?: DiffReviewVersion[]
  workflowId?: number | null
}

const CHAT_FEEDBACK_BODY_CLASS =
  "break-words text-text-primary [&_code]:rounded [&_code]:bg-surface-raised [&_code]:px-0.5 [&_code]:font-mono [&_h1]:font-semibold [&_h2]:font-semibold [&_h3]:font-semibold [&_pre]:rounded [&_pre]:bg-surface-raised [&_pre]:p-1.5 [&_pre]:font-mono [&_pre_code]:bg-transparent [&_pre_code]:px-0"

export function diffReviewFeedbackAllowed(jobState: string) {
  return jobState === "implemented" || jobState === "approved" || jobState === "failed"
}

export function useDiffReviewFeedback({
  baseSha,
  headSha,
  selectedPath,
  baseRef,
  buildContext,
  chatFeedback = [],
  diffReviewVersionId,
  enabled,
  headRef,
  includeAllVersions = false,
  jobId,
  commentSurfaces,
  onNavigateToFile,
  onViewCommentVersion,
  reviewAnnotationActions = [],
  reviewAnnotationCounts = [],
  reviewAnnotationPanels = [],
  reviewFilePaths = [],
  runId,
  supportsGlobalComments = false,
  surface,
  versions,
  workflowId
}: DiffReviewFeedbackOptions) {
  const { t } = useT("jobs")
  const queryClient = useQueryClient()
  const { confirm, dialog: confirmDialog } = useConfirm()
  // A mixed or invalid text selection must not fall back to a previous gutter target.
  const [range, setRange] = useState<ReturnType<typeof selectedDiffLines> | false>(null)
  const [chosen, setChosen] = useState<number | null>(null)
  const [selection, setSelection] = useState<DiffLineSelection | null>(null)
  const [body, setBody] = useState("")
  const [editing, setEditing] = useState<DiffReviewComment | null>(null)
  const [reviewCommentBody, setReviewCommentBody] = useState("")
  const [editingThreadId, setEditingThreadId] = useState<number | null>(null)
  const [editingThreadBody, setEditingThreadBody] = useState("")
  const [replyingId, setReplyingId] = useState<number | null>(null)
  const [replyBody, setReplyBody] = useState("")
  const [submitError, setSubmitError] = useState<string | null>(null)
  const search = diffReviewCommentsSearch({ surface, surfaces: commentSurfaces, baseRef, diffReviewVersionId, headRef, includeAllVersions, runId, workflowId })
  const commentQueryKey = ["jobs", String(jobId), "diff_review_comments", surface, search] as const
  const comments = useQuery({
    enabled,
    queryKey: commentQueryKey,
    queryFn: () => fetchDiffReviewComments(jobId, search)
  })

  const commentList = comments.data?.comments ?? []
  const selectedVersionComments = commentList.filter((comment) => comment.diff_review_version_id === diffReviewVersionId)
  const counts = useMemo(() => commentCountsByPath(selectedVersionComments), [selectedVersionComments])
  const diffThreads = useMemo(() => diffThreadsByPath(selectedVersionComments), [selectedVersionComments])
  const versionSummaries = useMemo(() => {
    return groupCommentsByVersion(commentList, versions).map((group) => ({
      count: group.comments.length,
      label: collapsedLabel(t, group.version, duplicateRunIds(versions || [])),
      marker: t("review_version_prefix", { version: group.version.version_index }),
      version: group.version,
      versionId: group.versionId
    }))
  }, [commentList, t, versions])
  // With all versions loaded, a draft (e.g. a reply to a reviewer note) may belong to a version other than the one being viewed; it must still be submittable.
  const actionableComments = (includeAllVersions ? commentList : selectedVersionComments).filter(isSubmittableDiffComment)
  const submittedComments = selectedVersionComments.filter((comment) => comment.state === "submitted")
  const handledComments = selectedVersionComments.filter((comment) => comment.state === "resolved" || comment.workflow?.state === "succeeded")
  const workflowActive = submittedComments.some((comment) => comment.workflow && !terminalWorkflowStates.has(comment.workflow.state))

  const createLineComment = useMutation({
    mutationFn: (input: DiffReviewCommentInput) => createDiffReviewComment(jobId, input),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    }
  })
  const createReviewComment = useMutation({
    mutationFn: (input: DiffReviewCommentInput) => createDiffReviewComment(jobId, input),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    }
  })
  const updateReviewComment = useMutation({
    mutationFn: ({ id, input, revision }: { id: number; input: Partial<DiffReviewCommentInput>; revision?: string | null }) =>
      updateDiffReviewComment(jobId, id, input, revision),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    }
  })
  const updateThreadComment = useMutation({
    mutationFn: ({ id, input }: { id: number; input: Partial<DiffReviewCommentInput> }) => updateDiffReviewComment(jobId, id, input),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    }
  })
  const resolveComment = useMutation({
    mutationFn: ({ id, versionId, revision }: { id: number; versionId?: number | null; revision?: string | null }) =>
      resolveDiffReviewComment(jobId, id, versionId, revision),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: commentQueryKey })
  })
  const replyToComment = useMutation({
    mutationFn: ({ id, body: replyText, versionId, revision }: { id: number; body: string; versionId?: number | null; revision?: string | null }) =>
      replyToDiffReviewComment(jobId, id, replyText, versionId, revision),
    onSuccess: () => {
      setReplyingId(null)
      setReplyBody("")
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    }
  })
  const deleteComment = useMutation({
    mutationFn: ({ id, versionId, revision }: { id: number; versionId?: number | null; revision?: string | null }) =>
      deleteDiffReviewComment(jobId, id, versionId, revision),
    onSuccess: (_, { id }) => {
      if (editing?.id === id) {
        setEditing(null)
        setBody("")
      }
      if (editingThreadId === id) {
        setEditingThreadId(null)
        setEditingThreadBody("")
      }
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    }
  })
  const submitComments = useMutation({
    mutationFn: (ids: number[]) => submitDiffReviewComments(jobId, ids, diffReviewVersionId, includeAllVersions),
    onSuccess: () => {
      setSubmitError(null)
      void queryClient.invalidateQueries({ queryKey: commentQueryKey })
    },
    onError: (error) => setSubmitError(errorMessage(error, t("review_submit_error")))
  })
  const discussComment = useMutation({
    mutationFn: (message: JobDiscussionChatMessage) => startJobDiscussionChat(jobId, message),
    onSuccess: (payload) => {
      window.location.assign(payload.redirect_to)
    }
  })

  useEffect(() => {
    setSelection(null)
    setEditing(null)
    setBody("")
    setEditingThreadId(null)
    setEditingThreadBody("")
    setChosen(null)
    setRange(null)
  }, [diffReviewVersionId, baseSha, headSha, jobId])
  useEffect(() => {
    if (selection && selectedPath && selectedPath !== selection.file.path) setSelection(null)
  }, [selectedPath, selection])

  useEffect(() => setChosen(null), [selectedPath])
  const account = useActionContext()?.snapshot().account
  const versionId = diffReviewVersionId
  const focused = selectedVersionComments.find((c) => c.id === chosen && c.path === selectedPath && c.anchor_kind === "line")
  const line = selection && selection.file.path === selectedPath ? selection : null
  const anchor = line && [line.side === "old" ? "left" : "right", line.line.oldLine ?? "", line.line.newLine ?? ""].join(":")
  const matches = selectedVersionComments.filter((c) => c.path === selectedPath && c.anchor_key === anchor)
  const comment = chosen !== null ? focused : matches.length === 1 ? matches[0] : undefined
  const lineActive = line && (chosen === null || focused?.anchor_key === anchor) ? line : null
  const draft = comment?.state === "draft" && comment.user_id === account ? comment : null
  const unresolved = comment && !["resolved", "superseded"].includes(comment.state) ? comment : null
  const pending = matches.filter((c) => c.user_id === account && isSubmittableDiffComment(c))
  const busy =
    createLineComment.isPending ||
    updateReviewComment.isPending ||
    deleteComment.isPending ||
    submitComments.isPending ||
    resolveComment.isPending ||
    replyToComment.isPending ||
    discussComment.isPending
  const scope = range === null &&
    enabled &&
    versionId &&
    (lineActive || focused) &&
    baseSha &&
    headSha && [
      baseSha,
      headSha,
      selectedPath,
      anchor,
      chosen,
      focused?.updated_at,
      focused?.state,
      busy,
      workflowActive,
      matches.map((c) => [c.id, c.state, c.updated_at, c.body])
    ]
  const disabled = busy ? t("workspaceActions.busy") : undefined
  const create = (value: string) =>
    createLineComment.mutateAsync(
      commentInputForSelection({ baseRef, body: value, buildContext, diffReviewVersionId, headRef, runId, selection: line!, surface, workflowId })
    )
  useJobActions(
    "diff",
    jobId,
    scope,
    {
      addComment: lineActive && { disabled, run: create },
      editComment: draft && {
        disabled,
        run: (value) => updateReviewComment.mutateAsync({ id: draft.id, revision: draft.updated_at, input: { body: value, diff_review_version_id: versionId } })
      },
      deleteComment: draft && { disabled, run: () => deleteComment.mutateAsync({ id: draft.id, revision: draft.updated_at, versionId }) },
      resolveThread: unresolved && { disabled, run: () => resolveComment.mutateAsync({ id: unresolved.id, revision: unresolved.updated_at, versionId }) },
      reply: unresolved && {
        disabled,
        run: (value) => replyToComment.mutateAsync({ id: unresolved.id, revision: unresolved.updated_at, body: value, versionId })
      },
      submitReview: lineActive &&
        pending.length > 0 && {
          disabled: disabled || (workflowActive ? t("workspaceActions.busy") : undefined),
          run: async (value) => {
            const drafts = [...pending]
            if (value) drafts.push((await create(value)).comments[0])
            await submitDiffReviewComments(
              jobId,
              drafts.map((c) => c.id),
              versionId,
              false,
              Object.fromEntries(drafts.map((c) => [c.id, c.updated_at]))
            )
            await queryClient.invalidateQueries({ queryKey: commentQueryKey })
          }
        },
      downloadDiff: lineActive &&
        line &&
        !line.file.is_image &&
        line.file.patch_status !== "binary" && {
          run: () => downloadFile(jobSourceFileDiffDownloadUrl(jobId, baseSha!, headSha!, line.file.path, line.file.previous_path))
        },
      permalink: lineActive &&
        line && {
          run: () => {
            const url = new URL(window.location.href)
            url.search = new URLSearchParams({
              tab: "source",
              diff_base: baseSha!,
              diff_head: headSha!,
              diff_path: line.file.path,
              diff_anchor: anchor!
            }).toString()
            url.hash = ""
            return navigator.clipboard.writeText(url.href)
          }
        },
      explain: lineActive &&
        line && {
          disabled,
          run: (value) =>
            discussComment.mutateAsync(
              discussionMessageForSelection({
                body: t("workspaceActions.explainPrompt", { value }),
                headRef: line.side === "old" ? baseSha : headSha,
                jobId,
                selection: line
              })
            )
        },
      requestRevision: lineActive && { disabled, run: (value) => create(t("workspaceActions.revisionPrompt", { value })) }
    },
    versionId ?? 0
  )

  useEffect(() => {
    if (range && range.path !== selectedPath) setRange(null)
  }, [range, selectedPath])
  const selected = range && range.path === selectedPath ? range : null
  const excerpt =
    selected && [selected.path, selected.side === "old" ? baseSha : headSha, selected.side, selected.first + "–" + selected.last, selected.text].join("\n")
  useJobActions(
    "diff",
    jobId,
    enabled && versionId && baseSha && headSha && excerpt && [baseSha, headSha, excerpt],
    {
      explain: excerpt
        ? {
            disabled: excerpt.length > 4000 ? t("workspaceActions.shorter") : undefined,
            run: async (value, { signal }) => {
              const result = await startJobDiscussionChat(jobId, { context: excerpt, draftNote: t("workspaceActions.explainPrompt", { value }) })
              if (!signal.aborted) window.location.assign(result.redirect_to)
            }
          }
        : false
    },
    versionId ?? 0
  )

  function startComment(nextSelection: DiffLineSelection) {
    if (!enabled) return
    setChosen(null)
    setRange(null)
    setSelection(nextSelection)
    setEditing(null)
    setBody("")
  }

  function saveComment() {
    const trimmed = body.trim()
    if (!trimmed) return
    if (editing) {
      updateReviewComment.mutate(
        { id: editing.id, input: { body: trimmed, diff_review_version_id: editing.diff_review_version_id } },
        { onSuccess: () => cancelComposer() }
      )
      return
    }
    if (!selection) return
    createLineComment.mutate(
      commentInputForSelection({
        baseRef,
        body: trimmed,
        buildContext,
        diffReviewVersionId,
        headRef,
        runId,
        selection,
        surface,
        workflowId
      }),
      { onSuccess: () => cancelComposer() }
    )
  }

  function editComment(comment: DiffReviewComment) {
    setSelection(null)
    setEditing(comment)
    setBody(comment.body)
  }

  function cancelComposer() {
    setSelection(null)
    setEditing(null)
    setBody("")
  }

  function discussComposing() {
    if (!selection) return
    const trimmed = body.trim()
    if (!trimmed) return
    const message = discussionMessageForSelection({ body: trimmed, headRef, jobId, selection })
    discussComment.mutate(message, { onSuccess: () => cancelComposer() })
  }

  function commentOnReview() {
    const trimmed = reviewCommentBody.trim()
    if (!trimmed) return
    createReviewComment.mutate(commentInputForGlobal({ baseRef, body: trimmed, diffReviewVersionId, headRef, runId, surface, workflowId }), {
      onSuccess: () => setReviewCommentBody("")
    })
  }

  function submitFeedback() {
    const trimmed = reviewCommentBody.trim()
    if (!trimmed) {
      submitComments.mutate(actionableComments.map((comment) => comment.id))
      return
    }
    createReviewComment.mutate(commentInputForGlobal({ baseRef, body: trimmed, diffReviewVersionId, headRef, runId, surface, workflowId }), {
      onSuccess: (payload) => {
        setReviewCommentBody("")
        const newCommentId = payload.comments[0]?.id
        const ids = actionableComments.map((comment) => comment.id)
        submitComments.mutate(newCommentId ? [...ids, newCommentId] : ids)
      }
    })
  }

  function startEditThread(thread: DiffReviewThread) {
    setEditingThreadId(thread.id)
    setEditingThreadBody(thread.body)
  }

  function saveEditThread() {
    const trimmed = editingThreadBody.trim()
    if (!trimmed || editingThreadId == null) return
    updateThreadComment.mutate(
      { id: editingThreadId, input: { body: trimmed, diff_review_version_id: diffReviewVersionId } },
      { onSuccess: () => cancelEditThread() }
    )
  }

  function cancelEditThread() {
    setEditingThreadId(null)
    setEditingThreadBody("")
  }

  function startReply(commentId: number) {
    setReplyingId(commentId)
    setReplyBody("")
  }

  function saveReply() {
    const trimmed = replyBody.trim()
    if (!trimmed || replyingId == null) return
    const comment = commentList.find((candidate) => candidate.id === replyingId)
    replyToComment.mutate({ id: replyingId, body: trimmed, versionId: comment?.diff_review_version_id ?? diffReviewVersionId })
  }

  function cancelReply() {
    setReplyingId(null)
    setReplyBody("")
  }

  async function requestDeleteComment(commentId: number, versionId?: number | null) {
    const confirmed = await confirm({
      message: t("review_delete_comment_confirm"),
      confirmLabel: t("review_delete_comment"),
      destructive: true
    })
    if (!confirmed) return
    deleteComment.mutate({ id: commentId, versionId })
  }

  const panel = enabled ? (
    <>
      <DiffReviewFeedbackPanel
        onChooseComment={(id) => {
          setRange(null)
          setChosen(id)
        }}
        actionableComments={actionableComments}
        body={body}
        chatFeedback={chatFeedback}
        comments={commentList}
        currentVersionId={diffReviewVersionId ?? null}
        createError={createReviewComment.error}
        createPending={createReviewComment.isPending}
        deleteError={deleteComment.error}
        deletePending={deleteComment.isPending}
        editing={editing}
        handledComments={handledComments}
        isComposing={Boolean(editing)}
        onBodyChange={setBody}
        onCancel={cancelComposer}
        onCancelReply={cancelReply}
        onChangeReplyBody={setReplyBody}
        onComment={commentOnReview}
        onDelete={(comment) => requestDeleteComment(comment.id, comment.diff_review_version_id)}
        onEdit={editComment}
        onReply={saveReply}
        onResolve={(comment) => resolveComment.mutate({ id: comment.id, versionId: comment.diff_review_version_id })}
        onReviewCommentBodyChange={setReviewCommentBody}
        onSave={saveComment}
        onStartReply={startReply}
        onSubmit={submitFeedback}
        onViewInDiff={(comment) => {
          if (onViewCommentVersion) {
            onViewCommentVersion(comment)
            return
          }
          if (!comment.path) return
          if (onNavigateToFile) {
            onNavigateToFile(comment.path)
            return
          }
          scrollToDiffAnchor(comment.path)
        }}
        replyBody={replyBody}
        replyError={replyToComment.error}
        replyPending={replyToComment.isPending}
        replyingId={replyingId}
        reviewAnnotationActions={reviewAnnotationActions}
        reviewAnnotationCounts={reviewAnnotationCounts}
        reviewAnnotationPanels={reviewAnnotationPanels}
        reviewFilePaths={reviewFilePaths}
        resolveError={resolveComment.error}
        resolveErrorCommentId={resolveComment.variables?.id ?? null}
        resolvePending={resolveComment.isPending}
        reviewCommentBody={reviewCommentBody}
        submitError={submitError}
        submitPending={submitComments.isPending}
        supportsGlobalComments={supportsGlobalComments}
        updateError={updateReviewComment.error}
        updatePending={updateReviewComment.isPending}
        versions={versions}
        workflowActive={workflowActive}
      />
      {confirmDialog}
    </>
  ) : null

  return {
    commentCounts: counts,
    commentsQuery: comments,
    composingBody: body,
    composingError: createLineComment.error,
    composingPending: createLineComment.isPending,
    composingSelection: selection,
    diffThreads,
    discussComposingError: discussComment.error,
    discussComposingPending: discussComment.isPending,
    editingThreadBody,
    editingThreadError:
      updateThreadComment.error && updateThreadComment.variables?.id === editingThreadId
        ? errorMessage(updateThreadComment.error, t("review_update_error"))
        : null,
    editingThreadId,
    onCancelComposing: cancelComposer,
    onCancelEditThread: cancelEditThread,
    onChangeComposingBody: setBody,
    onChangeEditingThreadBody: setEditingThreadBody,
    onSelectLines: enabled
      ? (root: HTMLElement) => {
          const next = selectedDiffLines(root)
          setRange(next ?? (window.getSelection()?.isCollapsed === false ? false : null))
          if (next && next.path !== selectedPath) onNavigateToFile?.(next.path)
        }
      : undefined,
    onCommentLine: enabled ? startComment : undefined,
    onDiscussComposing: discussComposing,
    onSaveComposing: saveComment,
    onDeleteThread: enabled ? (thread: DiffReviewThread) => requestDeleteComment(thread.id, diffReviewVersionId) : undefined,
    onSaveEditThread: saveEditThread,
    onStartEditThread: startEditThread,
    panel,
    versionSummaries,
    selectedCommentPath: selection?.file.path || editing?.path || null
  }
}

function DiffReviewFeedbackPanel({
  onChooseComment,
  actionableComments,
  body,
  chatFeedback,
  comments,
  createError,
  currentVersionId,
  createPending,
  deleteError,
  deletePending,
  editing,
  handledComments,
  isComposing,
  onBodyChange,
  onCancel,
  onCancelReply,
  onChangeReplyBody,
  onComment,
  onDelete,
  onEdit,
  onReply,
  onResolve,
  onReviewCommentBodyChange,
  onSave,
  onStartReply,
  onSubmit,
  onViewInDiff,
  replyBody,
  replyError,
  replyPending,
  replyingId,
  reviewAnnotationActions,
  reviewAnnotationCounts,
  reviewAnnotationPanels,
  reviewFilePaths,
  resolveError,
  resolveErrorCommentId,
  resolvePending,
  reviewCommentBody,
  submitError,
  submitPending,
  supportsGlobalComments,
  updateError,
  updatePending,
  versions,
  workflowActive
}: {
  onChooseComment: (id: number) => void
  actionableComments: DiffReviewComment[]
  body: string
  chatFeedback: JobFeedbackHistoryEntry[]
  comments: DiffReviewComment[]
  createError: Error | null
  currentVersionId: number | null
  createPending: boolean
  deleteError: Error | null
  deletePending: boolean
  editing: DiffReviewComment | null
  handledComments: DiffReviewComment[]
  isComposing: boolean
  onBodyChange: (body: string) => void
  onCancel: () => void
  onCancelReply: () => void
  onChangeReplyBody: (body: string) => void
  onComment: () => void
  onDelete: (comment: DiffReviewComment) => void
  onEdit: (comment: DiffReviewComment) => void
  onReply: () => void
  onResolve: (comment: DiffReviewComment) => void
  onReviewCommentBodyChange: (body: string) => void
  onSave: () => void
  onStartReply: (commentId: number) => void
  onSubmit: () => void
  onViewInDiff: (comment: DiffReviewComment) => void
  replyBody: string
  replyError: Error | null
  replyPending: boolean
  replyingId: number | null
  reviewAnnotationActions: DiffReviewAnnotationAction[]
  reviewAnnotationCounts: DiffReviewAnnotationCount[]
  reviewAnnotationPanels: DiffReviewAnnotationPanel[]
  reviewFilePaths: string[]
  resolveError: Error | null
  resolveErrorCommentId: number | null
  resolvePending: boolean
  reviewCommentBody: string
  submitError: string | null
  submitPending: boolean
  supportsGlobalComments: boolean
  updateError: Error | null
  updatePending: boolean
  versions?: DiffReviewVersion[]
  workflowActive: boolean
}) {
  const { t } = useT("jobs")
  const ambiguousRunIds = useMemo(() => duplicateRunIds(versions || []), [versions])
  const reviewItems = useMemo(
    () =>
      groupReviewSidebarItems({
        comments,
        chatFeedback,
        currentVersionId,
        reviewAnnotationPanels,
        reviewFilePaths,
        versions
      }),
    [chatFeedback, comments, currentVersionId, reviewAnnotationPanels, reviewFilePaths, versions]
  )
  const hasReviewItems = reviewItems.length > 0

  return (
    <section className="rounded border border-gray-200 bg-white p-4 dark:border-gray-700 dark:bg-gray-900">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="text-sm font-semibold text-gray-900 dark:text-gray-100">{t("review_feedback_title")}</h3>
        <div className="flex flex-wrap gap-2">
          <ReviewStatePill label={t("review_pending_state", { count: actionableComments.length })} tone="pending" />
          <ReviewStatePill
            label={workflowActive ? t("review_submitted_active") : t("review_handled_state", { count: handledComments.length })}
            tone={workflowActive ? "submitted" : "handled"}
          />
        </div>
      </div>
      {reviewAnnotationCounts.length > 0 ? (
        <div className="mt-3 flex flex-wrap gap-2">
          {reviewAnnotationCounts.map((count, index) => (
            <span className={`rounded border px-2 py-1 text-xs font-medium ${reviewAnnotationToneClass(count.tone)}`} key={String(count.id ?? index)}>
              {count.label ? `${count.label}: ` : null}
              {count.value ?? 0}
            </span>
          ))}
        </div>
      ) : null}
      {reviewAnnotationActions.length > 0 ? (
        <div className="mt-3 flex flex-wrap gap-2">
          {reviewAnnotationActions.map((action, index) => (
            <ReviewAnnotationActionButton action={action} key={String(action.id ?? index)} />
          ))}
        </div>
      ) : null}
      <div className="mt-3 space-y-4">
        {!hasReviewItems ? (
          <p className="text-sm text-gray-400 dark:text-gray-500">{t("review_no_comments")}</p>
        ) : (
          reviewItems.map((group) => {
            const isCurrent = group.versionId === currentVersionId
            return (
              <div key={group.versionId}>
                <VersionSectionHeader ambiguousRunIds={ambiguousRunIds} isCurrent={isCurrent} t={t} version={group.version} />
                <div className={isCurrent ? "mt-2 space-y-3" : surfaceClasses("warning", "sm", "mt-2 space-y-3")}>
                  {group.items.map((item) =>
                    item.kind === "annotation" ? (
                      <ReviewAnnotationCard item={item.panel} key={item.key} />
                    ) : item.kind === "chat_feedback" ? (
                      <ChatFeedbackCard entry={item.entry} key={item.key} t={t} />
                    ) : (
                      <CommentCard
                        comment={item.comment}
                        onChooseComment={onChooseComment}
                        deletePending={deletePending}
                        key={item.key}
                        onChangeReplyBody={onChangeReplyBody}
                        onCancelReply={onCancelReply}
                        onDelete={onDelete}
                        onEdit={onEdit}
                        onReply={onReply}
                        onResolve={onResolve}
                        onStartReply={onStartReply}
                        onViewInDiff={onViewInDiff}
                        replyBody={replyBody}
                        replyError={replyError}
                        replyPending={replyPending}
                        replyingId={replyingId}
                        resolveError={resolveErrorCommentId === item.comment.id ? resolveError : null}
                        resolvePending={resolvePending}
                        supportsGlobalComments={supportsGlobalComments}
                        t={t}
                      />
                    )
                  )}
                </div>
              </div>
            )
          })
        )}
      </div>
      {deleteError ? <p className="mt-2 text-xs text-danger-text">{errorMessage(deleteError, t("review_delete_error"))}</p> : null}

      {isComposing ? (
        <div className="mt-4 min-w-0 rounded border border-brand/30 bg-brand/5 p-3">
          <p className="break-words font-mono text-xs text-gray-600 dark:text-gray-300">{t("review_global_comment_label")}</p>
          <textarea
            aria-label={t("review_comment_body")}
            className="mt-2 min-h-24 w-full rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 shadow-sm focus:border-brand focus:outline-none focus:ring-2 focus:ring-brand/20 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
            onChange={(event) => onBodyChange(event.target.value)}
            value={body}
          />
          <div className="mt-2 flex flex-wrap gap-2">
            <Button disabled={!body.trim() || createPending || updatePending} onClick={onSave} size="sm">
              {editing ? t("review_save_comment") : t("review_create_comment")}
            </Button>
            <Button onClick={onCancel} size="sm" variant="secondary">
              {t("tags_cancel")}
            </Button>
          </div>
          {createError ? <p className="mt-2 text-xs text-danger-text">{errorMessage(createError, t("review_create_error"))}</p> : null}
          {updateError ? <p className="mt-2 text-xs text-danger-text">{errorMessage(updateError, t("review_update_error"))}</p> : null}
        </div>
      ) : null}

      <div className="mt-4 border-t border-gray-100 pt-4 dark:border-gray-800">
        {supportsGlobalComments ? (
          <textarea
            aria-label={t("review_global_comment_label")}
            className="mb-2 min-h-20 w-full rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 shadow-sm focus:border-brand focus:outline-none focus:ring-2 focus:ring-brand/20 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
            onChange={(event) => onReviewCommentBodyChange(event.target.value)}
            placeholder={t("review_global_comment_label")}
            value={reviewCommentBody}
          />
        ) : null}
        <div className="flex flex-wrap gap-2">
          {supportsGlobalComments ? (
            <Button disabled={!reviewCommentBody.trim() || createPending} onClick={onComment} variant="secondary">
              {t("review_comment_button")}
            </Button>
          ) : null}
          <Button disabled={(actionableComments.length === 0 && !reviewCommentBody.trim()) || submitPending || createPending} onClick={onSubmit}>
            {submitPending ? t("submitting") : t("review_submit_feedback")}
          </Button>
        </div>
        {createError ? <p className="mt-2 text-xs text-danger-text">{errorMessage(createError, t("review_create_error"))}</p> : null}
        {submitError ? <p className="mt-2 text-xs text-danger-text">{submitError}</p> : null}
      </div>
    </section>
  )
}

function ChatFeedbackCard({ entry, t }: { entry: JobFeedbackHistoryEntry; t: TFunction<"jobs"> }) {
  return (
    <div className="min-w-0 rounded border border-info-border bg-info-bg p-3 text-sm text-info-text" data-testid="review-chat-feedback">
      <div className="mb-2 flex items-center gap-2">
        <ChatBubbleIcon />
        <span className="text-xs font-semibold uppercase tracking-wide">{t("feedback_trigger_chat")}</span>
      </div>
      <div className={CHAT_FEEDBACK_BODY_CLASS}>
        <Markdown text={entry.body} />
      </div>
    </div>
  )
}

function VersionSectionHeader({
  ambiguousRunIds,
  isCurrent,
  t,
  version
}: {
  ambiguousRunIds?: Set<number>
  isCurrent: boolean
  t: TFunction<"jobs">
  version: DiffReviewVersion
}) {
  return (
    <div className="flex flex-wrap items-baseline justify-between gap-2 border-b border-border pb-1">
      <div className="min-w-0">
        <span className="text-sm font-semibold text-text-primary">{collapsedLabel(t, version, ambiguousRunIds)}</span>
        <p className="mt-0.5 break-words text-xs text-text-muted">{metadataSummary(t, version)}</p>
      </div>
      {isCurrent ? <Pill tone="success">{t("review_version_section_current")}</Pill> : null}
    </div>
  )
}

function CommentCard({
  onChooseComment,
  comment,
  deletePending,
  onCancelReply,
  onChangeReplyBody,
  onDelete,
  onEdit,
  onReply,
  onResolve,
  onStartReply,
  onViewInDiff,
  replyBody,
  replyError,
  replyPending,
  replyingId,
  resolveError,
  resolvePending,
  supportsGlobalComments,
  t
}: {
  onChooseComment: (id: number) => void
  comment: DiffReviewComment
  deletePending: boolean
  onCancelReply: () => void
  onChangeReplyBody: (body: string) => void
  onDelete: (comment: DiffReviewComment) => void
  onEdit: (comment: DiffReviewComment) => void
  onReply: () => void
  onResolve: (comment: DiffReviewComment) => void
  onStartReply: (commentId: number) => void
  onViewInDiff: (comment: DiffReviewComment) => void
  replyBody: string
  replyError: Error | null
  replyPending: boolean
  replyingId: number | null
  resolveError: Error | null
  resolvePending: boolean
  supportsGlobalComments: boolean
  t: TFunction<"jobs">
}) {
  const isGlobal = comment.anchor_kind === "review"

  return (
    <div
      className="min-w-0 rounded border border-gray-200 p-3 text-sm dark:border-gray-800"
      data-diff-review-comment-id={comment.id}
      onFocus={() => onChooseComment(comment.id)}
      onPointerDown={() => onChooseComment(comment.id)}
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="break-words font-mono text-xs text-gray-500 dark:text-gray-400">
          {isGlobal ? t("review_global_comment_label") : `${comment.path}:${comment.side === "left" ? comment.old_line : comment.new_line}`}
        </span>
        <ReviewStatePill
          label={comment.workflow ? `${comment.state} · ${comment.workflow.state}` : comment.state}
          tone={comment.state === "resolved" ? "handled" : comment.state === "submitted" ? "submitted" : "pending"}
        />
      </div>
      {!isGlobal && comment.diff_hunk ? (
        <div className="mt-2">
          <DiffHunkSnippet highlightLine={diffContextHighlightLine(comment)} hunk={comment.diff_hunk} />
        </div>
      ) : null}
      <p className="mt-2 whitespace-pre-wrap break-words text-gray-800 dark:text-gray-200">{comment.body}</p>
      <div className="mt-3 flex flex-wrap gap-2">
        {comment.state === "draft" && isGlobal ? (
          <Button onClick={() => onEdit(comment)} size="sm" variant="secondary">
            {t("review_edit_comment")}
          </Button>
        ) : null}
        {supportsGlobalComments && (comment.path || isGlobal) ? (
          <Button onClick={() => onViewInDiff(comment)} size="sm" variant="secondary">
            {t("review_view_in_diff")}
          </Button>
        ) : null}
        {comment.state !== "resolved" ? (
          <Button disabled={resolvePending} onClick={() => onResolve(comment)} size="sm" variant="secondary">
            {t("review_resolve_comment")}
          </Button>
        ) : null}
        {replyingId !== comment.id ? (
          <Button onClick={() => onStartReply(comment.id)} size="sm" variant="secondary">
            {t("review_reply_comment")}
          </Button>
        ) : null}
        {comment.state === "draft" ? (
          <Button disabled={deletePending} onClick={() => onDelete(comment)} size="sm" variant="danger">
            {t("review_delete_comment")}
          </Button>
        ) : null}
      </div>
      {resolveError ? <p className="mt-2 text-xs text-danger-text">{errorMessage(resolveError, t("review_resolve_error"))}</p> : null}
      {replyingId === comment.id ? (
        <div className="mt-3 rounded border border-brand/30 bg-brand/5 p-3">
          <textarea
            aria-label={t("review_reply_comment")}
            className="min-h-16 w-full rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 shadow-sm focus:border-brand focus:outline-none focus:ring-2 focus:ring-brand/20 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
            onChange={(event) => onChangeReplyBody(event.target.value)}
            value={replyBody}
          />
          <div className="mt-2 flex flex-wrap gap-2">
            <Button disabled={!replyBody.trim() || replyPending} onClick={onReply} size="sm">
              {t("review_send_reply")}
            </Button>
            <Button onClick={onCancelReply} size="sm" variant="secondary">
              {t("tags_cancel")}
            </Button>
          </div>
          {replyError ? <p className="mt-2 text-xs text-red-700 dark:text-red-300">{errorMessage(replyError, t("review_reply_error"))}</p> : null}
        </div>
      ) : null}
    </div>
  )
}

function commentInputForSelection({
  baseRef,
  body,
  buildContext,
  diffReviewVersionId,
  headRef,
  runId,
  selection,
  surface,
  workflowId
}: {
  baseRef?: string | null
  body: string
  buildContext?: (selection: DiffLineSelection) => Record<string, unknown>
  diffReviewVersionId?: number | null
  headRef?: string | null
  runId?: number | null
  selection: DiffLineSelection
  surface: string
  workflowId?: number | null
}): DiffReviewCommentInput {
  const left = selection.side === "old"
  return {
    surface,
    diff_review_version_id: diffReviewVersionId,
    base_ref: baseRef,
    head_ref: headRef,
    anchor_kind: "line",
    path: selection.file.path,
    side: left ? "left" : "right",
    old_line: selection.line.oldLine,
    new_line: selection.line.newLine,
    diff_hunk: hunkForLine(selection.file.patch, selection.line),
    body,
    context: {
      line_kind: selection.line.kind,
      line_text: selection.line.code,
      ...(workflowId ? { workflow_id: workflowId } : {}),
      ...(runId ? { run_id: runId } : {}),
      ...(buildContext?.(selection) || {})
    },
    ...(workflowId ? { workflow_id: workflowId } : {}),
    ...(runId ? { run_id: runId } : {})
  }
}

function commentInputForGlobal({
  baseRef,
  body,
  diffReviewVersionId,
  headRef,
  runId,
  surface,
  workflowId
}: {
  baseRef?: string | null
  body: string
  diffReviewVersionId?: number | null
  headRef?: string | null
  runId?: number | null
  surface: string
  workflowId?: number | null
}): DiffReviewCommentInput {
  const anchorKind: DiffReviewCommentAnchorKind = "review"
  return {
    surface,
    diff_review_version_id: diffReviewVersionId,
    base_ref: baseRef,
    head_ref: headRef,
    anchor_kind: anchorKind,
    body,
    context: {
      ...(workflowId ? { workflow_id: workflowId } : {}),
      ...(runId ? { run_id: runId } : {})
    },
    ...(workflowId ? { workflow_id: workflowId } : {}),
    ...(runId ? { run_id: runId } : {})
  }
}

function diffContextHighlightLine(comment: DiffReviewComment): string | null {
  const lineText = comment.context?.line_text
  if (typeof lineText !== "string") return null
  const lineKind = comment.context?.line_kind
  if (lineKind === "add") return `+${lineText}`
  if (lineKind === "delete") return `-${lineText}`
  return ` ${lineText}`
}

function discussionMessageForSelection({
  body,
  headRef,
  jobId,
  selection
}: {
  body: string
  headRef?: string | null
  jobId: number | string
  selection: DiffLineSelection
}) {
  const line = selection.side === "old" ? selection.line.oldLine : selection.line.newLine
  const hunk = hunkForLine(selection.file.patch, selection.line)

  return {
    context: [
      "The operator opened this chat discussion from an unposted diff draft. No review comment was created.",
      `Job: JOB-${jobId}`,
      `Revision: ${headRef || "unknown"}`,
      `File: ${selection.file.path}`,
      `Side: ${selection.side}`,
      `Selected line: ${line ?? "unknown"}`,
      `Selected source: ${selection.line.marker}${selection.line.code}`,
      ...(hunk ? ["", "Surrounding diff hunk:", "```diff", hunk, "```"] : [])
    ].join("\n"),
    draftNote: body
  }
}

export function hunkForLine(patch: string | null | undefined, line: DiffLineSelection["line"]) {
  if (!patch) return null
  const rows = splitLines(patch)
  const parsedLines = parseUnifiedDiff(patch)
  const index = parsedLines.findIndex(
    (parsedLine) =>
      parsedLine.kind === line.kind &&
      parsedLine.code === line.code &&
      (line.oldLine == null || parsedLine.oldLine === line.oldLine) &&
      (line.newLine == null || parsedLine.newLine === line.newLine) &&
      (line.oldLine != null || line.newLine != null)
  )
  if (index === -1) return rows.find((row) => row.startsWith("@@ ")) || null
  return rows.slice(Math.max(0, index - 4), Math.min(rows.length, index + 5)).join("\n")
}

function commentCountsByPath(comments: DiffReviewComment[]) {
  return comments.reduce<Record<string, number>>((counts, comment) => {
    if (comment.state === "resolved" || comment.state === "superseded") return counts
    if (!comment.path) return counts
    counts[comment.path] = (counts[comment.path] || 0) + 1
    return counts
  }, {})
}

function diffThreadsByPath(comments: DiffReviewComment[]) {
  return comments.reduce<Record<string, Record<string, DiffReviewThread[]>>>((paths, comment) => {
    if (comment.state === "superseded") return paths
    if (!comment.path) return paths
    const pathThreads = paths[comment.path] || {}
    const anchorThreads = pathThreads[comment.anchor_key] || []
    pathThreads[comment.anchor_key] = [
      ...anchorThreads,
      {
        id: comment.id,
        author: comment.user?.display_name || comment.user?.email_address,
        body: comment.body,
        state: comment.state,
        workflowState: comment.workflow?.state || null
      }
    ]
    paths[comment.path] = pathThreads
    return paths
  }, {})
}

type CommentVersionGroup = {
  comments: DiffReviewComment[]
  version: DiffReviewVersion
  versionId: number
}

type ReviewSidebarItem =
  | {
      kind: "annotation"
      key: string
      panel: DiffReviewAnnotationPanel
      path: string | null
      line: number | null
    }
  | {
      kind: "chat_feedback"
      key: string
      entry: JobFeedbackHistoryEntry
      path: null
      line: null
    }
  | {
      kind: "comment"
      key: string
      comment: DiffReviewComment
      path: string | null
      line: number | null
    }

type ReviewSidebarGroup = {
  items: ReviewSidebarItem[]
  version: DiffReviewVersion
  versionId: number
}

function groupReviewSidebarItems({
  chatFeedback,
  comments,
  currentVersionId,
  reviewAnnotationPanels,
  reviewFilePaths,
  versions
}: {
  chatFeedback: JobFeedbackHistoryEntry[]
  comments: DiffReviewComment[]
  currentVersionId: number | null
  reviewAnnotationPanels: DiffReviewAnnotationPanel[]
  reviewFilePaths: string[]
  versions?: DiffReviewVersion[]
}): ReviewSidebarGroup[] {
  const fileOrder = new Map(reviewFilePaths.map((path, index) => [path, index]))
  const groups = new Map<number, ReviewSidebarGroup>()

  for (const group of groupCommentsByVersion(comments, versions)) {
    groups.set(group.versionId, {
      version: group.version,
      versionId: group.versionId,
      items: group.comments.map((comment) => ({
        kind: "comment",
        key: `comment:${comment.id}`,
        comment,
        path: comment.path,
        line: commentLineNumber(comment)
      }))
    })
  }

  for (const panel of reviewAnnotationPanels) {
    const item = annotationPanelSidebarItem(panel)
    const versionId = annotationPanelVersionId(panel) ?? currentVersionId ?? versions?.[0]?.id ?? 0
    const group = groups.get(versionId) ?? {
      version: versionForGroup(versionId, null, versions),
      versionId,
      items: []
    }
    group.items.push(item)
    groups.set(versionId, group)
  }

  for (const entry of chatFeedback) {
    const matchingVersion = versions?.find((candidate) => candidate.workflow_id === entry.workflow_id)
    const fallbackVersionId = currentVersionId ?? latestVersion(versions)?.id
    const versionId = matchingVersion?.id ?? fallbackVersionId
    if (versionId == null) continue

    const version = matchingVersion ?? versionForGroup(versionId, null, versions)
    const group = groups.get(versionId) ?? { version, versionId, items: [] }
    group.items.push({
      kind: "chat_feedback",
      key: `chat-feedback:${entry.workflow_id ?? entry.created_at ?? versionId}`,
      entry,
      path: null,
      line: null
    })
    groups.set(versionId, group)
  }

  return [...groups.values()]
    .map((group) => ({
      ...group,
      items: [...group.items].sort((a, b) => compareReviewSidebarItems(a, b, fileOrder))
    }))
    .sort((a, b) => a.version.version_index - b.version.version_index || a.versionId - b.versionId)
}

function latestVersion(versions?: DiffReviewVersion[]) {
  return versions?.reduce<DiffReviewVersion | null>((latest, candidate) => {
    if (!latest || candidate.version_index > latest.version_index) return candidate
    return latest
  }, null)
}

function annotationPanelSidebarItem(panel: DiffReviewAnnotationPanel): ReviewSidebarItem {
  const props = panel.props ?? {}
  const notes = Array.isArray(props.notes) ? props.notes : []
  const firstNote = notes[0]
  const note = firstNote && typeof firstNote === "object" ? (firstNote as Record<string, unknown>) : props
  const path = typeof note.path === "string" ? note.path : null
  const line = typeof note.start_line === "number" ? note.start_line : null

  return {
    kind: "annotation",
    key: `annotation:${String(panel.id ?? `${path ?? "review"}:${line ?? 0}`)}`,
    panel,
    path,
    line
  }
}

function annotationPanelVersionId(panel: DiffReviewAnnotationPanel) {
  if (typeof panel.diff_review_version_id === "number") return panel.diff_review_version_id

  const props = panel.props ?? {}
  return typeof props.diff_review_version_id === "number" ? props.diff_review_version_id : null
}

function compareReviewSidebarItems(a: ReviewSidebarItem, b: ReviewSidebarItem, fileOrder: Map<string, number>) {
  if (a.kind === "chat_feedback" && b.kind !== "chat_feedback") return -1
  if (b.kind === "chat_feedback" && a.kind !== "chat_feedback") return 1

  const aPathOrder = a.path ? (fileOrder.get(a.path) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER
  const bPathOrder = b.path ? (fileOrder.get(b.path) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER
  if (aPathOrder !== bPathOrder) return aPathOrder - bPathOrder
  if (a.path && b.path && a.path !== b.path) return a.path.localeCompare(b.path)

  const aLine = a.line ?? Number.MAX_SAFE_INTEGER
  const bLine = b.line ?? Number.MAX_SAFE_INTEGER
  if (aLine !== bLine) return aLine - bLine
  return a.key.localeCompare(b.key)
}

function commentLineNumber(comment: DiffReviewComment) {
  if (comment.side === "left") return comment.old_line
  return comment.new_line
}

// Groups the sidebar's full (all-versions) comment list into per-version
// sections, ordered by version_index -- the richer metadata comes from the
// full `versions` array (job_id-scoped) when the caller has one; a comment's
// own embedded `diff_review_version` is enough of a fallback for callers
// (e.g. a single run's diff) that only ever have one version in play.
function groupCommentsByVersion(comments: DiffReviewComment[], versions?: DiffReviewVersion[]): CommentVersionGroup[] {
  const order: number[] = []
  const groups = new Map<number, CommentVersionGroup>()
  for (const comment of comments) {
    const versionId = comment.diff_review_version_id
    const existing = groups.get(versionId)
    if (existing) {
      existing.comments.push(comment)
      continue
    }
    order.push(versionId)
    groups.set(versionId, { comments: [comment], version: versionForGroup(versionId, comment.diff_review_version, versions), versionId })
  }
  return order.map((versionId) => groups.get(versionId)!).sort((a, b) => a.version.version_index - b.version.version_index || a.versionId - b.versionId)
}

function versionForGroup(versionId: number, embedded: DiffReviewComment["diff_review_version"], versions?: DiffReviewVersion[]): DiffReviewVersion {
  const full = versions?.find((candidate) => candidate.id === versionId)
  if (full) return full
  if (embedded) {
    return {
      id: embedded.id,
      version_index: embedded.version_index,
      base_sha: embedded.base_sha,
      head_sha: embedded.head_sha,
      base_ref: embedded.base_ref,
      head_ref: embedded.head_ref,
      workflow_id: null,
      workflow: null,
      run_id: null,
      trigger_kind: embedded.trigger_kind,
      label: embedded.label,
      reason: embedded.reason,
      truncated: false,
      files_count: 0,
      comments_count: 0,
      metadata: {},
      created_at: null
    }
  }
  return {
    id: versionId,
    version_index: 0,
    base_sha: "",
    head_sha: "",
    base_ref: null,
    head_ref: null,
    workflow_id: null,
    workflow: null,
    run_id: null,
    trigger_kind: null,
    label: null,
    reason: null,
    truncated: false,
    files_count: 0,
    comments_count: 0,
    metadata: {},
    created_at: null
  }
}

function diffReviewCommentsSearch({
  baseRef,
  diffReviewVersionId,
  headRef,
  includeAllVersions,
  runId,
  surface,
  surfaces,
  workflowId
}: {
  baseRef?: string | null
  diffReviewVersionId?: number | null
  headRef?: string | null
  includeAllVersions?: boolean
  runId?: number | null
  surface: string
  surfaces?: string[]
  workflowId?: number | null
}) {
  const params = new URLSearchParams({ surface: (surfaces && surfaces.length > 0 ? surfaces : [surface]).join(",") })
  if (includeAllVersions) {
    params.set("all_versions", "1")
  } else {
    if (diffReviewVersionId) params.set("diff_review_version_id", String(diffReviewVersionId))
    if (baseRef) params.set("base_ref", baseRef)
    if (headRef) params.set("head_ref", headRef)
  }
  if (runId) params.set("run_id", String(runId))
  if (workflowId) params.set("workflow_id", String(workflowId))
  return `?${params.toString()}`
}

function scrollToDiffAnchor(path: string) {
  document.querySelector(`[data-diff-file="${CSS.escape(path)}"]`)?.scrollIntoView({ block: "center" })
}

function ReviewStatePill({ label, tone }: { label: string; tone: "pending" | "submitted" | "handled" }) {
  const className = {
    handled: "bg-emerald-100 text-emerald-700 dark:bg-emerald-950/60 dark:text-emerald-200",
    pending: "bg-amber-100 text-amber-700 dark:bg-amber-950/60 dark:text-amber-200",
    submitted: "bg-info/10 text-info"
  }[tone]
  return <span className={`inline-flex items-center rounded px-2 py-0.5 text-xs font-medium ${className}`}>{label}</span>
}

function reviewAnnotationToneClass(tone: string | null | undefined) {
  if (tone === "danger") return "border-danger-border bg-danger-bg text-danger-text"
  if (tone === "warning") return "border-warning-border bg-warning-bg text-warning-text"
  if (tone === "success") return "border-success-border bg-success-bg text-success-text"
  if (tone === "info") return "border-info-border bg-info-bg text-info-text"
  return "border-border bg-surface-raised text-text-primary"
}

const terminalWorkflowStates = new Set(["succeeded", "failed", "cancelled", "blocked"])
const retryableWorkflowStates = new Set(["failed", "cancelled"])

function isSubmittableDiffComment(comment: DiffReviewComment) {
  if (comment.state === "draft") return true
  if (comment.state !== "submitted") return false

  return retryableWorkflowStates.has(comment.workflow?.state || "")
}
