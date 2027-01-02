import type { Terminal } from "xterm"
import { useActionContext } from "@app/actions/ActionScope"
import { useTerminalActions } from "../terminalActions"
import { TerminalForm } from "../components/TerminalForm"
import { keepPreviousData, useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useMemo, useState } from "react"
import { matchPath, Navigate, useLocation, useNavigate } from "react-router-dom"
import {
  createTerminalSession,
  fetchTerminalSessions,
  fetchTerminalWorkspaces,
  killTerminalSession,
  type TerminalSessionRecord,
  type TerminalSessionsPayload
} from "../api/terminal"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { Button } from "@app/components/Button"
import { CloseIcon } from "@app/components/CloseIcon"
import { Input } from "@app/components/Input"
import { TerminalStream, type TerminalConnectionState } from "../components/TerminalStream"
import type { TerminalWorkspaceRecord } from "../api/terminal"
import type { BootstrapPayload } from "@app/api/bootstrap"

const terminalSessionsQueryKey = ["terminal_sessions"] as const
const terminalWorkspacesQueryKey = ["terminal_workspaces"] as const
const pickerSections: TerminalWorkspaceRecord["section"][] = ["interesting_workflows", "coding_chats", "workers"]

export function TerminalRoute() {
  const location = useLocation()
  const root = location.pathname.startsWith("/app-shell/") ? "/app-shell/terminal" : "/terminal"
  if (!matchPath(root, location.pathname)) {
    // The sidebar also renders this page for unknown nested paths. An empty
    // explicit ID keeps those disconnected while allowing manual tab selection.
    const bookmark = matchPath(`${root}/sessions/:id`, location.pathname)
    const id = bookmark?.params.id ?? ""
    return <Navigate replace to={{ pathname: root, search: `?session=${encodeURIComponent(id)}` }} />
  }

  const ids = new URLSearchParams(location.search).getAll("session")
  const requested = ids.length === 0 ? null : ids.length === 1 ? ids[0] : ""
  // Recheck the running list on each visit, including browser history navigation.
  return <TerminalPage key={location.key} requested={requested} />
}

function TerminalPage({ requested }: { requested: string | null }) {
  const { t } = useT("terminal")
  const { t: tCommon } = useT("common")
  usePageTitle(tCommon("page_title_terminal"))
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const canCreate = queryClient.getQueryData<BootstrapPayload>(["bootstrap"])?.current_user?.admin === true
  const [defaultId, setDefaultId] = useState<number | null>(null)
  const [workspacePickerOpen, setWorkspacePickerOpen] = useState(false)

  const sessionsQuery = useQuery({
    queryKey: terminalSessionsQueryKey,
    queryFn: ({ signal }) => fetchTerminalSessions({ signal }),
    retry: requested === null ? undefined : false,
    staleTime: 0,
    refetchInterval: 5000
  })

  const checking = sessionsQuery.isPending || (requested !== null && !sessionsQuery.isFetchedAfterMount && !sessionsQuery.isError)
  const sessions = checking || sessionsQuery.isError ? [] : (sessionsQuery.data?.sessions ?? [])
  const [workspaceSearch, setWorkspaceSearch] = useState("")
  const workspacesQuery = useQuery({
    queryKey: [...terminalWorkspacesQueryKey, workspaceSearch.trim()],
    queryFn: ({ signal }) => fetchTerminalWorkspaces({ query: workspaceSearch, signal }),
    enabled: workspacePickerOpen,
    placeholderData: keepPreviousData,
    staleTime: 0
  })
  const workspaces = workspacesQuery.data?.workspaces ?? []
  const pickerGroups = useMemo(() => workspacePickerGroups(workspaces, workspaceSearch), [workspaces, workspaceSearch])
  const activeSession =
    requested === null
      ? (sessions.find((session) => session.id === defaultId) ?? sessions[0])
      : sessions.find((session) => String(session.id) === requested && !session.finished_at)

  const [split, setSplit] = useState(false)
  const [secondId, setSecondId] = useState<number>()
  const [secondFocused, setSecondFocused] = useState(false)
  const [firstTerminal, setFirstTerminal] = useState<Terminal>()
  const [secondTerminal, setSecondTerminal] = useState<Terminal>()
  const [form, setForm] = useState<{ kind: "find" | "rename"; id: number; revision?: string; account: number }>()
  const scope = useActionContext()?.snapshot()
  const alternatives = sessions.filter((item) => !item.managed && !item.finished_at && item.id !== activeSession?.id)
  const second = activeSession && split ? alternatives.find((item) => item.id === secondId) : undefined
  const focused = secondFocused ? second : activeSession
  const terminal = secondFocused ? secondTerminal : firstTerminal
  const refresh = () => queryClient.invalidateQueries({ queryKey: terminalSessionsQueryKey })
  useTerminalActions({
    session: focused,
    terminal,
    split,
    refresh,
    openPicker: () => setWorkspacePickerOpen(true),
    openSplit: () => setSplit(true),
    openForm: (kind) => {
      if (focused && scope) setForm({ kind, id: focused.id, revision: focused.revision, account: scope.account })
    }
  })

  const createMutation = useMutation({
    mutationFn: createTerminalSession,
    onSuccess(payload) {
      queryClient.setQueryData(terminalSessionsQueryKey, (current: TerminalSessionsPayload | undefined) => {
        if (!current) return { sessions: [payload.session] }
        return {
          ...current,
          sessions: [payload.session, ...current.sessions.filter((session) => session.id !== payload.session.id)]
        }
      })
      setWorkspacePickerOpen(false)
      if (split && !second && activeSession) {
        setSecondId(payload.session.id)
        setSecondFocused(true)
      } else {
        navigate(`?session=${payload.session.id}`, { replace: true })
      }
    }
  })

  const killMutation = useMutation({
    mutationFn: killTerminalSession,
    onSuccess(payload) {
      queryClient.setQueryData(terminalSessionsQueryKey, (current: TerminalSessionsPayload | undefined) => {
        if (!current) return current
        return {
          ...current,
          sessions: current.sessions.filter((session) => session.id !== payload.session.id)
        }
      })
    }
  })

  useEffect(() => {
    if (requested === null && activeSession) setDefaultId(activeSession.id)
  }, [requested, activeSession])

  return (
    <main aria-label={tCommon("terminal_aria")} className="flex h-screen flex-col overflow-hidden bg-gray-950 text-gray-100">
      <div className="flex min-h-0 flex-1 flex-col">
        <div className="flex shrink-0 items-center gap-2 border-b border-gray-800 bg-gray-900 px-3 py-2">
          <div className="flex min-w-0 flex-1 items-center gap-1 overflow-x-auto" role="tablist" aria-label={tCommon("terminal.sessions")}>
            {sessions.map((session) => (
              <div
                className={`group inline-flex h-9 min-w-0 max-w-64 items-center gap-2 rounded border px-2 text-sm ${focused?.id === session.id ? "border-brand bg-brand text-on-brand" : "border-gray-700 bg-gray-900 text-gray-300 hover:border-gray-600 hover:bg-gray-800"}`}
                key={session.id}
              >
                <button
                  aria-selected={focused?.id === session.id}
                  className="min-w-0 truncate"
                  onClick={() => {
                    if (split && (session.id === activeSession?.id || session.id === second?.id)) {
                      setSecondFocused(session.id === second?.id)
                      return
                    }
                    navigate(`?session=${session.id}`, { replace: true })
                  }}
                  role="tab"
                  type="button"
                >
                  {session.name}
                </button>
                <button
                  aria-label={tCommon("terminal.close_session", { name: session.name })}
                  className="inline-flex h-6 w-6 shrink-0 items-center justify-center rounded text-gray-400 hover:bg-gray-700 hover:text-white disabled:opacity-50"
                  disabled={killMutation.isPending}
                  onClick={() => killMutation.mutate(session.id)}
                  type="button"
                >
                  <CloseIcon className="h-3.5 w-3.5" />
                </button>
              </div>
            ))}
          </div>
          {canCreate ? (
            <div className="relative shrink-0">
              <button
                aria-expanded={workspacePickerOpen}
                aria-haspopup="menu"
                className="inline-flex h-9 w-9 items-center justify-center rounded border border-gray-700 bg-gray-900 text-lg font-semibold text-gray-100 hover:border-brand hover:text-brand-emphasis"
                onClick={() => setWorkspacePickerOpen((open) => !open)}
                type="button"
              >
                +
              </button>
              {workspacePickerOpen ? (
                <div
                  className="absolute right-0 z-20 mt-2 w-96 max-w-[calc(100vw-2rem)] rounded border border-gray-700 bg-gray-900 shadow-xl"
                  role="menu"
                  onKeyDown={(event) => {
                    if (event.key === "Escape") {
                      event.stopPropagation()
                      setWorkspacePickerOpen(false)
                    }
                  }}
                >
                  <div className="border-b border-gray-800 p-2">
                    <Input
                      aria-label={t("terminal:search_workspaces")}
                      autoFocus
                      className="h-9 rounded border-gray-700 bg-gray-950 py-0 text-gray-100 placeholder:text-gray-500"
                      onChange={(event) => setWorkspaceSearch(event.target.value)}
                      placeholder={t("terminal:search_workspaces_placeholder")}
                      type="search"
                      value={workspaceSearch}
                    />
                  </div>
                  <div className="max-h-[28rem] overflow-y-auto py-1">
                    {pickerGroups.length > 0 ? (
                      pickerGroups.map((group) => (
                        <section className="border-b border-gray-800 last:border-b-0" key={group.section}>
                          <div className="px-3 pb-1 pt-2 text-[11px] font-semibold uppercase tracking-normal text-gray-500">{group.title}</div>
                          {group.items.map((workspace) => (
                            <button
                              className="block w-full px-3 py-2 text-left text-sm text-gray-100 hover:bg-gray-800 disabled:opacity-50"
                              disabled={createMutation.isPending || workspace.available === false}
                              key={workspace.key}
                              onClick={() => createMutation.mutate(workspace)}
                              role="menuitem"
                              title={workspace.available === false ? (workspace.disabled_reason ?? undefined) : undefined}
                              type="button"
                            >
                              <span className="flex min-w-0 items-center gap-2">
                                <span className="min-w-0 flex-1 truncate font-medium">{workspace.label}</span>
                                {workspace.actionability ? (
                                  <span className="shrink-0 rounded border border-gray-700 px-1.5 py-0.5 text-[10px] text-gray-400">
                                    {workspace.actionability}
                                  </span>
                                ) : null}
                              </span>
                              <span className="block truncate text-xs text-gray-400">
                                {workspace.disabled_reason || workspace.secondary_text || workspace.working_directory}
                              </span>
                              {workspace.secondary_text ? (
                                <span className="block truncate font-mono text-[11px] text-gray-500">{workspace.working_directory}</span>
                              ) : null}
                            </button>
                          ))}
                        </section>
                      ))
                    ) : (
                      <div className="px-3 py-8 text-center text-sm text-gray-400">{t("terminal:no_workspace_matches")}</div>
                    )}
                  </div>
                </div>
              ) : null}
            </div>
          ) : null}
        </div>

        {checking ? (
          <div className="flex flex-1 items-center justify-center text-sm text-gray-400">{tCommon("terminal.loading")}</div>
        ) : sessionsQuery.isError ? (
          <div className="flex flex-1 items-center justify-center text-sm text-red-300">{tCommon("terminal.load_error")}</div>
        ) : activeSession ? (
          <div className="flex min-h-0 flex-1 flex-col sm:flex-row">
            <div
              className="flex min-h-0 min-w-0 flex-1 overflow-hidden"
              onFocusCapture={() => setSecondFocused(false)}
              onPointerDown={() => setSecondFocused(false)}
            >
              <TerminalPane key={activeSession.id} session={activeSession} onTerminal={setFirstTerminal} />
            </div>
            {split && (
              <div className="flex min-h-0 min-w-0 flex-1 flex-col border-l border-border">
                <div className="flex items-center justify-between gap-2 bg-gray-900 p-2 text-sm text-gray-100">
                  <span className="truncate">{second?.name ?? t("choose_session")}</span>
                  <button
                    type="button"
                    aria-label={t("close_split")}
                    onClick={() => {
                      setSplit(false)
                      setSecondId(undefined)
                      setSecondFocused(false)
                    }}
                  >
                    <CloseIcon />
                  </button>
                </div>
                {second ? (
                  <div
                    className="flex min-h-0 min-w-0 flex-1 overflow-hidden"
                    onFocusCapture={() => setSecondFocused(true)}
                    onPointerDown={() => setSecondFocused(true)}
                  >
                    <TerminalPane key={second.id} session={second} onTerminal={setSecondTerminal} />
                  </div>
                ) : (
                  <div className="overflow-auto p-3">
                    {alternatives.map((item) => (
                      <button
                        type="button"
                        className="block w-full truncate p-2 text-left"
                        key={item.id}
                        onClick={() => {
                          setSecondId(item.id)
                          setSecondFocused(true)
                        }}
                      >
                        {item.name} · #{item.id}
                      </button>
                    ))}
                    {alternatives.length === 0 && <p>{t("no_second")}</p>}
                  </div>
                )}
              </div>
            )}
          </div>
        ) : (
          <div className="flex flex-1 items-center justify-center text-sm text-gray-400">
            {requested === null ? tCommon("terminal.empty") : t("session_unavailable")}
          </div>
        )}
      </div>
      {form &&
        focused &&
        form.id === focused.id &&
        form.revision === focused.revision &&
        scope?.plugins.includes("terminal") &&
        scope.account === form.account && (
          <TerminalForm kind={form.kind} session={focused} terminal={terminal} account={form.account} close={() => setForm(undefined)} refresh={refresh} />
        )}
    </main>
  )
}

export function TerminalPane({ session, onTerminal }: { session: TerminalSessionRecord; onTerminal?: (terminal?: Terminal) => void }) {
  const { t } = useT("common")
  const queryClient = useQueryClient()
  const [connected, setConnected] = useState(true)
  const elapsed = useElapsedTime(session.started_at)
  const killMutation = useMutation({
    mutationFn: () => killTerminalSession(session.id),
    onSuccess(payload) {
      queryClient.setQueryData(terminalSessionsQueryKey, (current: TerminalSessionsPayload | undefined) => {
        if (!current) return current
        return {
          ...current,
          sessions: current.sessions.filter((item) => item.id !== payload.session.id)
        }
      })
    }
  })

  return (
    <div className="relative flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden">
      <TerminalStream
        className="relative flex min-h-0 flex-1 flex-col"
        onConnectionChange={(state: TerminalConnectionState) => setConnected(state.connected)}
        onTerminal={onTerminal}
        terminalSessionId={session.id}
      />
      <div className="flex shrink-0 items-center gap-3 border-t border-gray-800 bg-gray-900 px-3 py-2 text-xs text-gray-300">
        <span className={connected ? "text-emerald-300" : "text-gray-500"}>
          {connected ? `● ${t("terminal.connected")}` : `○ ${t("terminal.disconnected")}`}
        </span>
        <span className="min-w-0 flex-1 truncate font-mono">{session.working_directory}</span>
        <span>{elapsed}</span>
        <Button variant="danger" size="sm" disabled={killMutation.isPending} onClick={() => killMutation.mutate()}>
          {t("terminal.kill")}
        </Button>
      </div>
    </div>
  )
}

type WorkspacePickerGroup = {
  section: TerminalWorkspaceRecord["section"]
  title: string
  items: TerminalWorkspaceRecord[]
}

function workspacePickerGroups(workspaces: TerminalWorkspaceRecord[], search: string): WorkspacePickerGroup[] {
  const query = search.trim().toLowerCase()
  const filtered =
    query.length > 0
      ? workspaces.filter((workspace) => workspaceSearchText(workspace).includes(query))
      : workspaces.filter((workspace) => workspace.default_visible !== false)
  const limit = query.length > 0 ? 20 : 3

  return pickerSections.flatMap((section) => {
    const items = filtered.filter((workspace) => workspace.section === section).slice(0, limit)
    if (items.length === 0) return []

    return [
      {
        section,
        title: items[0].section_title,
        items
      }
    ]
  })
}

function workspaceSearchText(workspace: TerminalWorkspaceRecord) {
  return [
    workspace.search_text,
    workspace.key,
    workspace.label,
    workspace.secondary_text,
    workspace.working_directory,
    workspace.worker_hostname,
    workspace.worker_storage_key,
    workspace.queue_name
  ]
    .filter(Boolean)
    .join(" ")
    .toLowerCase()
}

function useElapsedTime(startedAt: string) {
  const [now, setNow] = useState(() => Date.now())

  useEffect(() => {
    const id = window.setInterval(() => setNow(Date.now()), 1000)
    return () => window.clearInterval(id)
  }, [])

  return useMemo(() => {
    const seconds = Math.max(0, Math.floor((now - new Date(startedAt).getTime()) / 1000))
    const minutes = Math.floor(seconds / 60)
    const hours = Math.floor(minutes / 60)
    if (hours > 0) return `${hours}h ${minutes % 60}m`
    if (minutes > 0) return `${minutes}m ${seconds % 60}s`
    return `${seconds}s`
  }, [now, startedAt])
}

// Default export is what the plugin component loaders require
// (app/frontend/pluginSidebarPages.tsx and siblings resolve
// `<plugin>/<Component>` to this module and read `.default`).
export default TerminalRoute
