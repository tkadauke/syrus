import { useJobActions } from "../routes/jobDetail/jobActions"
import { useEffect, useRef, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { useT } from "../hooks/useT"
import {
  fetchDeploy,
  fetchPreview,
  fetchPreviewLogs,
  mergePreviewLogs,
  previewLogCursor,
  startDeploy,
  startPreview,
  stopPreview,
  type DeployWorkflowRecord,
  type PreviewEnvironmentRecord,
  type PreviewLogsPayload,
  type PreviewProjectRecord,
  type PreviewStatusPayload
} from "../api/jobs"
import { createDirectJob } from "../api/directJobs"
import { errorMessage } from "../lib/errorMessage"
import { Button, buttonClasses } from "./Button"
import { CloseIcon } from "./CloseIcon"
import { Modal } from "./Modal"
import { Select } from "./Select"
import { routePrefix, withRoutePrefix } from "../lib/routing"

const ACTIVE_STATES = ["starting", "seeding", "running", "stopping"] as const
const ACTIVE_DEPLOY_STATES = ["queued", "running"] as const
const POLL_INTERVAL_MS = 3000

function isActive(state: PreviewEnvironmentRecord["state"]) {
  return (ACTIVE_STATES as readonly string[]).includes(state)
}

function isDeployActive(state: DeployWorkflowRecord["state"]) {
  return (ACTIVE_DEPLOY_STATES as readonly string[]).includes(state)
}

// Task language for the coding agent, not UI copy — always English regardless
// of the operator's locale, matching every other prompt-generation path.
function buildPreviewFixPrompt(errorMessage: string) {
  return `Syrus's preview feature diagnosed this repository's preview process as unreachable:

"${errorMessage}"

The app starts and passes its own local health check, but is not reachable from the network host Syrus's preview proxy uses to reach it. This almost always means the preview start command binds its server to 127.0.0.1/localhost only instead of all interfaces.

Please fix this repository's preview start command (in .syrus.yml's \`preview.start\`, or the equivalent dev-server start script) so the app binds to 0.0.0.0 while still listening on the port Syrus provides. Common fixes: pass a \`-b 0.0.0.0\` / \`--host 0.0.0.0\` flag to the server command, or change a hardcoded 127.0.0.1/localhost bind host in code or config to 0.0.0.0. Verify the fix doesn't regress normal local usage.`
}

function useCountdown(expiresAt: string | null) {
  const [remaining, setRemaining] = useState<string | null>(null)

  useEffect(() => {
    if (!expiresAt) {
      setRemaining(null)
      return
    }

    function update() {
      const ms = new Date(expiresAt!).getTime() - Date.now()
      if (ms <= 0) {
        setRemaining(null)
        return
      }
      const totalSeconds = Math.floor(ms / 1000)
      const minutes = Math.floor(totalSeconds / 60)
      const seconds = totalSeconds % 60
      setRemaining(`${minutes}m ${String(seconds).padStart(2, "0")}s`)
    }

    update()
    const id = window.setInterval(update, 1000)
    return () => window.clearInterval(id)
  }, [expiresAt])

  return remaining
}

// Shared preview control panel for both job-scoped previews (JobDetail) and
// repository-scoped "preview main" previews (RepositoryDetail) — both hit the
// same PreviewEnvironment/PreviewProxyMiddleware machinery server-side, just
// scoped to a different owning record. queryKeyPrefix + entityId namespace
// this panel's own TanStack Query cache entries so a job preview and a
// repository preview never collide; queryKey is the caller's own detail
// page cache key, invalidated on every preview state change.
export function PreviewPanel({
  queryKeyPrefix,
  entityId,
  repositoryId,
  previewPath,
  previewLogsPath,
  canStart,
  initialPreview,
  jobRevision,
  initialPreviewProjects = [],
  previewUnavailableReason,
  deployPath,
  canDeploy,
  initialDeploy,
  queryKey
}: {
  queryKeyPrefix: string
  entityId: number
  repositoryId: number
  previewPath: string
  previewLogsPath: string
  canStart: boolean
  initialPreview: PreviewEnvironmentRecord | null
  jobRevision?: number
  initialPreviewProjects?: PreviewProjectRecord[]
  previewUnavailableReason?: string | null
  deployPath?: string
  canDeploy?: boolean
  initialDeploy?: DeployWorkflowRecord | null
  queryKey: readonly unknown[]
}) {
  const { t } = useT("jobs")
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const location = useLocation()
  const [error, setError] = useState<string | null>(null)
  const [deployError, setDeployError] = useState<string | null>(null)
  const previewQueryKey = [`${queryKeyPrefix}-preview`, entityId] as const
  const deployQueryKey = [`${queryKeyPrefix}-deploy`, entityId] as const
  const [selectedProjectId, setSelectedProjectId] = useState<string | null>(() => {
    const storageKey = previewProjectStorageKey(queryKeyPrefix, entityId)
    return initialPreview?.project_id || window.localStorage.getItem(storageKey) || initialPreviewProjects[0]?.id || null
  })

  const preview = useQuery({
    queryKey: previewQueryKey,
    queryFn: async () => {
      // The project list is static; only the first (server-rendered) copy is needed.
      const data = await fetchPreview(previewPath, { includeProjects: false })
      const known = queryClient.getQueryData<PreviewStatusPayload>(previewQueryKey)?.preview_projects ?? initialPreviewProjects
      return { ...data, preview_projects: data.preview_projects ?? known }
    },
    initialData: { preview: initialPreview, preview_projects: initialPreviewProjects },
    staleTime: 0,
    refetchInterval: (query) => {
      const env = query.state.data?.preview
      return env && isActive(env.state) ? POLL_INTERVAL_MS : false
    }
  })

  const env = preview.data.preview
  const previewProjects = preview.data.preview_projects ?? initialPreviewProjects
  const previewProjectIds = previewProjects.map((project) => project.id).join("\u0000")
  const selectedPreviewProjectId =
    previewProjects.length > 1
      ? (previewProjects.find((project) => project.id === selectedProjectId)?.id ?? previewProjects[0]?.id ?? null)
      : (previewProjects[0]?.id ?? selectedProjectId)

  useEffect(() => {
    if (previewProjects.length <= 1) return
    if (selectedProjectId && previewProjects.some((project) => project.id === selectedProjectId)) return

    const nextProjectId = previewProjects[0]?.id ?? null
    setSelectedProjectId(nextProjectId)

    const storageKey = previewProjectStorageKey(queryKeyPrefix, entityId)
    if (nextProjectId) {
      window.localStorage.setItem(storageKey, nextProjectId)
    } else {
      window.localStorage.removeItem(storageKey)
    }
  }, [entityId, previewProjectIds, previewProjects, queryKeyPrefix, selectedProjectId])

  // Workflow/Run/Step state changes only broadcast a granular AppEvent that
  // invalidates the workflows-tab query (see appEvents.ts's
  // workflowOnlyJobEvent routing), not this page's detail query — so, like
  // the preview poll above, this polls itself while a deploy is in flight
  // instead of relying on the live-update channel.
  const deploy = useQuery({
    queryKey: deployQueryKey,
    queryFn: () => fetchDeploy(deployPath as string),
    select: (data) => data.deploy,
    initialData: { deploy: initialDeploy ?? null },
    enabled: Boolean(deployPath),
    staleTime: 0,
    refetchInterval: (query) => {
      const workflow = query.state.data?.deploy
      return workflow && isDeployActive(workflow.state) ? POLL_INTERVAL_MS : false
    }
  })

  const deployRecord = deploy.data

  function reviewedPath(path: string) {
    if (jobRevision == null) return path
    return path + (path.includes("?") ? "&" : "?") + "expected_revision=" + jobRevision
  }

  const start = useMutation({
    mutationFn: (project: string | null) => startPreview(project ? reviewedPath(previewPath) : previewPath, project),
    onSuccess: (data) => {
      queryClient.setQueryData(previewQueryKey, { preview: data.preview, preview_projects: data.preview_projects ?? previewProjects })
      void queryClient.invalidateQueries({ queryKey })
      if (data.preview.project_id) {
        window.localStorage.setItem(previewProjectStorageKey(queryKeyPrefix, entityId), data.preview.project_id)
        setSelectedProjectId(data.preview.project_id)
      }
      setError(null)
    },
    onError: (err) => setError(errorMessage(err, t("preview_failed")))
  })

  const stop = useMutation({
    mutationFn: (id: number | null) => stopPreview(id ? reviewedPath(`${previewPath}?preview_id=${id}`) : previewPath),
    onSuccess: (data) => {
      queryClient.setQueryData(previewQueryKey, { preview: data.preview, preview_projects: previewProjects })
      void queryClient.invalidateQueries({ queryKey })
      setError(null)
    },
    onError: (err) => setError(errorMessage(err, t("preview_failed")))
  })

  const deployMutation = useMutation({
    mutationFn: (reviewed: boolean) => startDeploy(reviewed ? reviewedPath(deployPath!) : deployPath!),
    onSuccess: (data) => {
      queryClient.setQueryData(deployQueryKey, { deploy: data.deploy })
      void queryClient.invalidateQueries({ queryKey })
      setDeployError(null)
    },
    onError: (err) => setDeployError(errorMessage(err, t("deploy_failed")))
  })

  const fixPreview = useMutation({
    mutationFn: () =>
      createDirectJob({
        repositoryId: String(repositoryId),
        agentProvider: "",
        model: "",
        effortLevel: "",
        questionEagerness: null,
        epicId: "",
        title: t("preview_fix_job_title"),
        prompt: buildPreviewFixPrompt(env?.error_message ?? ""),
        priority: "high",
        createMore: false,
        files: []
      }),
    onSuccess: (created) => navigate(withRoutePrefix(created.redirect_to, routePrefix(location.pathname))),
    onError: (err) => setError(errorMessage(err, t("preview_fix_error")))
  })

  const countdown = useCountdown(env?.state === "running" ? env.expires_at : null)
  const expired = env?.state === "running" && env.expires_at != null && new Date(env.expires_at) <= new Date()

  const showDeploy = Boolean(deployPath) && (canDeploy || Boolean(deployRecord))

  const previewUnavailableMessage = previewUnavailableReason === "no_affected_preview_project" ? t("preview_no_affected_project") : null

  const [logsId, setLogsId] = useState<number | null>(null)
  const [deployReview, setDeployReview] = useState<string | null>(null)
  const deliveryKey = JSON.stringify([entityId, jobRevision, deployRecord?.id, deployRecord?.state, canDeploy, deployPath])
  const active = env && isActive(env.state)
  const running = env?.state === "running" && !expired
  const busy = start.isPending || stop.isPending
  const disabled = busy ? t("workspaceActions.busy") : undefined
  const previewUrl = running && safeHttpUrl(env.url ?? undefined)
  useJobActions(
    "delivery",
    entityId,
    queryKeyPrefix === "job" && [deliveryKey, env?.id, env?.state, previewUrl, expired, canStart, selectedPreviewProjectId, busy, deployMutation.isPending],
    {
      startPreview: canStart &&
        !active && {
          disabled: disabled || (!selectedPreviewProjectId ? t("workspaceActions.project") : undefined),
          run: () => start.mutateAsync(selectedPreviewProjectId)
        },
      stopPreview: active && env.state !== "stopping" && { disabled, run: () => stop.mutateAsync(env.id) },
      copyPreview: previewUrl ? { run: () => navigator.clipboard.writeText(previewUrl) } : false,
      previewLogs: active && { run: () => setLogsId(env.id) },
      deploy: !!canDeploy &&
        !!deployPath && {
          disabled: deployMutation.isPending || (deployRecord && isDeployActive(deployRecord.state)) ? t("workspaceActions.busy") : undefined,
          run: () => setDeployReview(deliveryKey)
        }
    },
    env?.id
  )

  if (!canStart && !env && !showDeploy && !previewUnavailableMessage) return null

  const isPending = start.isPending || stop.isPending

  return (
    <section className="rounded border border-gray-200 bg-white p-4 text-sm dark:border-gray-700 dark:bg-gray-900" aria-label={t("preview_section")}>
      {logsId && logsId === env?.id && active ? (
        <PreviewLogsModal
          queryKeyPrefix={queryKeyPrefix + "-" + logsId}
          entityId={entityId}
          onClose={() => setLogsId(null)}
          previewLogsPath={previewLogsPath + "?preview_id=" + logsId}
          running={running}
        />
      ) : null}
      {deployReview === deliveryKey && canDeploy && deployPath ? (
        <Modal open label={t("workspaceActions.deploy")} onClose={() => setDeployReview(null)}>
          <h2 className="font-semibold">{t("workspaceActions.deploy")}</h2>
          <p className="my-3">{t("workspaceActions.deployPrompt", { id: entityId })}</p>
          <DeployControls
            deploy={deployRecord ?? null}
            canDeploy
            isPending={deployMutation.isPending}
            onDeploy={() => {
              setDeployReview(null)
              deployMutation.mutate(true)
            }}
            prefix={routePrefix(location.pathname)}
            t={t}
          />
          <Button variant="secondary" onClick={() => setDeployReview(null)}>
            {t("workspaceActions.cancel")}
          </Button>
        </Modal>
      ) : null}
      <h2 className="font-semibold text-gray-900 dark:text-gray-100">{t("preview_section")}</h2>
      <div className="mt-3 space-y-2">
        {previewUnavailableMessage ? <p className="text-xs text-gray-500 dark:text-gray-400">{previewUnavailableMessage}</p> : null}
        {canStart || env ? (
          <>
            {error ? (
              <p className="text-xs text-red-600 dark:text-red-400" role="alert">
                {error}
              </p>
            ) : null}
            <PreviewControls
              env={env ?? null}
              canStart={canStart}
              expired={expired}
              isPending={isPending}
              previewProjects={previewProjects}
              selectedProjectId={selectedPreviewProjectId}
              onSelectProject={(projectId) => {
                setSelectedProjectId(projectId)
                window.localStorage.setItem(previewProjectStorageKey(queryKeyPrefix, entityId), projectId)
              }}
              onStart={() => start.mutate(previewProjects.length > 1 ? selectedPreviewProjectId : null)}
              onStop={() => stop.mutate(null)}
              t={t}
            />
            {env ? (
              <PreviewLogs queryKeyPrefix={queryKeyPrefix} entityId={entityId} previewLogsPath={previewLogsPath} running={env.state === "running"} />
            ) : null}
            {env?.state === "running" && !expired && countdown ? (
              <p className="text-xs text-gray-500 dark:text-gray-400">{t("preview_expires_in", { time: countdown })}</p>
            ) : null}
            {expired ? <p className="text-xs text-amber-600 dark:text-amber-400">{t("preview_expired")}</p> : null}
            {env?.state === "failed" && env.error_message ? (
              <p className="text-xs text-red-600 dark:text-red-400" role="alert">
                {env.error_message}
              </p>
            ) : null}
            {env?.state === "failed" && env.error_reason === "not_reachable" ? (
              <Button size="sm" disabled={fixPreview.isPending} onClick={() => fixPreview.mutate()}>
                {t("preview_fix_button")}
              </Button>
            ) : null}
          </>
        ) : null}
        {showDeploy ? (
          <div className={canStart || env ? "mt-2 border-t border-gray-100 pt-2 dark:border-gray-800" : ""}>
            {deployError ? (
              <p className="text-xs text-red-600 dark:text-red-400" role="alert">
                {deployError}
              </p>
            ) : null}
            <DeployControls
              deploy={deployRecord ?? null}
              canDeploy={Boolean(canDeploy)}
              isPending={deployMutation.isPending}
              onDeploy={() => deployMutation.mutate(false)}
              prefix={routePrefix(location.pathname)}
              t={t}
            />
          </div>
        ) : null}
      </div>
    </section>
  )
}

function previewProjectStorageKey(queryKeyPrefix: string, entityId: number) {
  return `syrus:${queryKeyPrefix}:${entityId}:preview_project_id`
}

function PreviewLogs({
  queryKeyPrefix,
  entityId,
  previewLogsPath,
  running
}: {
  queryKeyPrefix: string
  entityId: number
  previewLogsPath: string
  running: boolean
}) {
  const { t } = useT("jobs")
  const [open, setOpen] = useState(false)

  return (
    <div className="pt-1">
      <button
        className="text-xs font-medium text-gray-600 underline decoration-gray-300 underline-offset-2 hover:text-gray-900 dark:text-gray-300 dark:hover:text-gray-100"
        onClick={() => setOpen(true)}
        type="button"
      >
        {t("preview_view_logs")}
      </button>
      {open ? (
        <PreviewLogsModal
          queryKeyPrefix={queryKeyPrefix}
          entityId={entityId}
          onClose={() => setOpen(false)}
          previewLogsPath={previewLogsPath}
          running={running}
        />
      ) : null}
    </div>
  )
}

function PreviewLogsModal({
  queryKeyPrefix,
  entityId,
  previewLogsPath,
  running,
  onClose
}: {
  queryKeyPrefix: string
  entityId: number
  previewLogsPath: string
  running: boolean
  onClose: () => void
}) {
  const { t } = useT("jobs")
  const queryClient = useQueryClient()
  const closeRef = useRef<HTMLButtonElement>(null)

  const logs = useQuery({
    queryKey: [`${queryKeyPrefix}-preview-logs`, entityId],
    queryFn: async ({ queryKey }) => {
      // Ask only for bytes appended since the last response, then fold them in.
      const previous = queryClient.getQueryData<PreviewLogsPayload>(queryKey)
      return mergePreviewLogs(previous, await fetchPreviewLogs(previewLogsPath, previewLogCursor(previous)))
    },
    staleTime: 0,
    refetchInterval: running ? POLL_INTERVAL_MS : false
  })

  return (
    <Modal
      className="flex max-h-[80vh] w-full max-w-2xl flex-col rounded-lg bg-white shadow-xl dark:bg-gray-900"
      initialFocusRef={closeRef}
      labelledBy="preview-logs-modal-title"
      onClose={onClose}
      open
    >
      <div className="flex items-center justify-between border-b border-gray-200 p-4 dark:border-gray-700">
        <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100" id="preview-logs-modal-title">
          {t("preview_logs_modal_title")}
        </h2>
        <button
          aria-label={t("preview_logs_close")}
          className="rounded p-1 text-gray-500 hover:bg-gray-100 hover:text-gray-800 dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-100"
          onClick={onClose}
          ref={closeRef}
          type="button"
        >
          <CloseIcon className="h-4 w-4" />
        </button>
      </div>
      <div className="space-y-2 overflow-auto p-4">
        {logs.isPending ? <p className="text-xs text-gray-500 dark:text-gray-400">{t("preview_logs_loading")}</p> : null}
        {logs.isError ? <p className="text-xs text-red-600 dark:text-red-400">{t("preview_logs_error")}</p> : null}
        {logs.data?.logs.length === 0 ? <p className="text-xs text-gray-500 dark:text-gray-400">{t("preview_logs_empty")}</p> : null}
        {logs.data?.logs.map((log) => (
          <div className="overflow-hidden rounded border border-gray-200 dark:border-gray-700" key={log.path}>
            <div className="flex items-center justify-between bg-gray-50 px-2 py-1 text-xs font-medium text-gray-600 dark:bg-gray-800 dark:text-gray-300">
              <span>{log.path}</span>
              {log.missing ? <span className="text-amber-600 dark:text-amber-400">{t("preview_logs_missing")}</span> : null}
            </div>
            <pre className="max-h-56 overflow-auto bg-gray-950 p-2 text-2xs leading-4 text-gray-100" tabIndex={0}>
              {log.missing ? "" : log.content || t("preview_logs_empty_content")}
            </pre>
          </div>
        ))}
      </div>
    </Modal>
  )
}

function PreviewControls({
  env,
  canStart,
  expired,
  isPending,
  previewProjects,
  selectedProjectId,
  onSelectProject,
  onStart,
  onStop,
  t
}: {
  env: PreviewEnvironmentRecord | null
  canStart: boolean
  expired: boolean
  isPending: boolean
  previewProjects: PreviewProjectRecord[]
  selectedProjectId: string | null | undefined
  onSelectProject: (projectId: string) => void
  onStart: () => void
  onStop: () => void
  t: ReturnType<typeof useT>["t"]
}) {
  const state = env?.state

  if (!state || state === "stopped" || state === "failed") {
    if (!canStart && !expired) return null
    return (
      <div className="space-y-2">
        {previewProjects.length > 1 ? (
          <label className="block text-xs font-medium text-gray-600 dark:text-gray-300">
            <span className="mb-1 block">{t("preview_project_label")}</span>
            <Select className="py-1.5" value={selectedProjectId ?? ""} onChange={(event) => onSelectProject(event.currentTarget.value)}>
              {previewProjects.map((project) => (
                <option key={project.id} value={project.id}>
                  {project.label}
                </option>
              ))}
            </Select>
          </label>
        ) : null}
        <Button size="sm" disabled={isPending || (previewProjects.length > 1 && !selectedProjectId)} onClick={onStart}>
          {t("preview_start")}
        </Button>
      </div>
    )
  }

  if (state === "starting") {
    return (
      <span className="inline-flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-400">
        <Spinner />
        {t("preview_starting")}
      </span>
    )
  }

  if (state === "seeding") {
    return (
      <span className="inline-flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-400">
        <Spinner />
        {t("preview_seeding")}
      </span>
    )
  }

  if (state === "stopping") {
    return (
      <span className="inline-flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-400">
        <Spinner />
        {t("preview_stopping")}
      </span>
    )
  }

  if (state === "running") {
    if (expired) {
      return (
        <Button size="sm" disabled={isPending} onClick={onStart}>
          {t("preview_restart")}
        </Button>
      )
    }

    return (
      <div className="flex flex-wrap items-center gap-2">
        {env!.project_label ? <span className="text-xs text-gray-500 dark:text-gray-400">{env!.project_label}</span> : null}
        <a className={buttonClasses("success", "sm")} href={env!.url ?? "#"} rel="noopener noreferrer" target="_blank">
          {t("preview_open")}
        </a>
        <Button variant="secondary" size="sm" disabled={isPending} onClick={onStop}>
          {t("preview_stop")}
        </Button>
      </div>
    )
  }

  return null
}

function DeployControls({
  deploy,
  canDeploy,
  isPending,
  onDeploy,
  prefix,
  t
}: {
  deploy: DeployWorkflowRecord | null
  canDeploy: boolean
  isPending: boolean
  onDeploy: () => void
  prefix: string
  t: ReturnType<typeof useT>["t"]
}) {
  const state = deploy?.state
  const deployButton = canDeploy ? (
    <button
      className="rounded border border-brand px-3 py-1.5 text-xs font-medium text-brand-emphasis hover:bg-brand/10 disabled:cursor-not-allowed disabled:opacity-50 dark:border-brand-emphasis dark:text-brand-emphasis dark:hover:bg-gray-800"
      disabled={isPending}
      onClick={onDeploy}
      type="button"
    >
      {state ? t("deploy_again_button") : t("deploy_button")}
    </button>
  ) : null

  if (!state) return deployButton

  const viewLink = (
    <Link
      className="text-xs font-medium text-gray-600 underline decoration-gray-300 underline-offset-2 hover:text-gray-900 dark:text-gray-300 dark:hover:text-gray-100"
      to={withRoutePrefix(deploy!.path, prefix)}
    >
      {t("deploy_view")}
    </Link>
  )

  if (state === "queued" || state === "running") {
    return (
      <div className="flex flex-wrap items-center gap-2">
        <span className="inline-flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-400">
          <Spinner />
          {state === "queued" ? t("deploy_queued") : t("deploy_running")}
        </span>
        {viewLink}
      </div>
    )
  }

  const releaseUrl = safeHttpUrl(deploy?.outputs?.zealot_release_url)
  const releaseLink = releaseUrl ? (
    <a className="text-xs font-medium text-brand-emphasis underline underline-offset-2" href={releaseUrl} rel="noopener noreferrer" target="_blank">
      {t("deploy_release_link")}
    </a>
  ) : null

  const statusLabel =
    state === "succeeded" ? (
      <span className="text-xs font-medium text-emerald-700 dark:text-emerald-400">{t("deploy_succeeded")}</span>
    ) : (
      <span className="text-xs font-medium text-red-600 dark:text-red-400">{state === "cancelled" ? t("deploy_cancelled") : t("deploy_failed_status")}</span>
    )

  return (
    <div className="flex flex-wrap items-center gap-2">
      {statusLabel}
      {releaseLink}
      {viewLink}
      {deployButton}
    </div>
  )
}

// Typed-deploy outputs come from a repository's own scripts, so only http(s)
// values become links.
function safeHttpUrl(value: string | undefined): string | null {
  if (!value) return null
  try {
    const url = new URL(value)
    return url.protocol === "http:" || url.protocol === "https:" ? url.toString() : null
  } catch {
    // handled-error-expected: a malformed URL from a repository script is simply not linked.
    return null
  }
}

function Spinner() {
  return (
    <svg aria-hidden="true" className="h-3 w-3 animate-spin text-gray-400" fill="none" viewBox="0 0 24 24">
      <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" />
      <path className="opacity-75" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4z" fill="currentColor" />
    </svg>
  )
}

export function PreviewStopModal({ onStop, onKeepRunning }: { onStop: () => void; onKeepRunning: () => void }) {
  const { t } = useT("jobs")
  const cancelRef = useRef<HTMLButtonElement>(null)

  return (
    <Modal
      className="w-full max-w-md rounded-lg bg-white shadow-xl dark:bg-gray-900"
      initialFocusRef={cancelRef}
      labelledBy="preview-stop-modal-title"
      onClose={onKeepRunning}
      open
    >
      <div className="space-y-4 p-5">
        <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100" id="preview-stop-modal-title">
          {t("preview_stop_on_action_title")}
        </h2>
        <p className="text-sm text-gray-700 dark:text-gray-300">{t("preview_stop_on_action_body")}</p>
        <div className="flex justify-end gap-3">
          <Button variant="secondary" onClick={onKeepRunning} ref={cancelRef}>
            {t("preview_keep_running")}
          </Button>
          <Button variant="danger" onClick={onStop}>
            {t("preview_stop_yes")}
          </Button>
        </div>
      </div>
    </Modal>
  )
}
