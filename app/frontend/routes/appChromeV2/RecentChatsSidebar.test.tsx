import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { ChatBookmark, ChatGoal, ChatGroupRecord, ChatNavRecord, ChatPayload, ChatsIndexPayload } from "../../api/chats"
import type { ProviderAvailability } from "../../api/providerAvailability"
import { jsonResponse } from "../../testSupport"
import { applyAppEvent } from "../../lib/appEvents"
import { updateChatUnread } from "../../lib/chatCache"
import { RecentChatsSidebar } from "./RecentChatsSidebar"

const SIDEBAR_SETTINGS_KEY = "syrus.recent_chats_sidebar.settings"
const EXPANDED_COWORKER_THREADS_KEY = "syrus.recent_chats_sidebar.expanded_coworker_threads"

function LocationProbe() {
  const location = useLocation()
  return <div data-testid="location">{location.pathname}</div>
}

function renderSidebar(
  chats: ChatNavRecord[],
  options: {
    availableAgents?: ChatsIndexPayload["available_agents"]
    availableChatTypes?: ChatsIndexPayload["available_chat_types"]
    featureFlags?: Record<string, boolean>
    groups?: ChatGroupRecord[]
    onCloseDrawer?: () => void
    onNotice?: (message: string | null) => void
    onStartChat?: (repositoryId?: number | null) => void
    prefix?: string
    providerAvailability?: Record<string, ProviderAvailability>
    renderOptions?: Parameters<typeof render>[1]
  } = {}
) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  queryClient.setQueryData<ChatsIndexPayload>(
    ["chats", "recent"],
    chatsIndexPayload({
      available_agents: options.availableAgents,
      available_chat_types: options.availableChatTypes,
      groups: options.groups ?? [chatGroup({ chats })]
    })
  )

  const view = render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter initialEntries={["/"]}>
        <RecentChatsSidebar
          featureFlags={options.featureFlags ?? {}}
          onCloseDrawer={options.onCloseDrawer ?? (() => {})}
          onNotice={options.onNotice ?? (() => {})}
          onStartChat={options.onStartChat}
          prefix={options.prefix ?? ""}
          providerAvailability={options.providerAvailability}
          userPresent
        />
        <LocationProbe />
      </MemoryRouter>
    </QueryClientProvider>,
    options.renderOptions
  )
  return { ...view, queryClient }
}

function withMatchMedia(matches: boolean) {
  const original = Object.getOwnPropertyDescriptor(window, "matchMedia")
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches,
      media: query,
      onchange: null,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn()
    }))
  })

  return () => {
    if (original) Object.defineProperty(window, "matchMedia", original)
    else Reflect.deleteProperty(window, "matchMedia")
  }
}

describe("RecentChatsSidebar active chat highlighting", () => {
  it("creates one side chat action only on a coworker's main-chat row", async () => {
    const fetchSpy = vi.fn(async (_input: RequestInfo | URL, _init?: RequestInit) => jsonResponse({ chat_path: "/chats/44" }, 201))
    vi.stubGlobal("fetch", fetchSpy)
    const { queryClient } = renderSidebar([
      chatNav({
        id: 1,
        title: "Maya",
        agent_appearance: {
          name: "Maya",
          accent_hex: "#B6492E",
          avatar_key: null,
          avatar_url: null,
          coworker_id: 7,
          coworker_chat_role: "main",
          side_chat_action_path: "/api/v1/app/coworkers/7/chats"
        }
      }),
      chatNav({
        id: 2,
        title: "Maya side",
        agent_appearance: {
          name: "Maya",
          accent_hex: "#B6492E",
          avatar_key: null,
          avatar_url: null,
          coworker_id: 7,
          coworker_chat_role: "side",
          side_chat_action_path: "/api/v1/app/coworkers/7/chats"
        }
      })
    ])
    const invalidateQueries = vi.spyOn(queryClient, "invalidateQueries")

    const action = screen.getByRole("button", { name: "New side chat with Maya" })
    fireEvent.click(action)
    expect(action).toBeDisabled()
    fireEvent.click(action)

    await waitFor(() => expect(fetchSpy.mock.calls.filter(([, init]) => init?.method === "POST")).toHaveLength(1))
    expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["chats", "recent"] })
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/chats/44"))
    expect(screen.getAllByRole("button", { name: "New side chat with Maya" })).toHaveLength(1)
  })

  it("keeps the side-chat action in the rightmost slot and shifts main-chat controls left", () => {
    renderSidebar([
      chatNav({
        id: 1,
        title: "Maya",
        active_goal: chatGoal(),
        pending_proposal_count: 1,
        agent_appearance: {
          name: "Maya",
          accent_hex: "#B6492E",
          avatar_key: null,
          avatar_url: null,
          coworker_id: 7,
          coworker_chat_role: "main",
          side_chat_action_path: "/api/v1/app/coworkers/7/chats"
        }
      })
    ])

    const link = screen.getByRole("link", { name: "Maya" })
    const sideChatAction = screen.getByRole("button", { name: "New side chat with Maya" })
    const chatActionSlot = screen.getByTestId("recent-chat-action-slot")

    expect(link).toHaveClass("pr-16")
    expect(sideChatAction).toHaveClass("right-2")
    expect(chatActionSlot).toHaveClass("right-10")
    expect(screen.getByTestId("recent-chat-marker-slot")).toBe(link.lastElementChild)
  })

  it("lazily loads named side chats under their coworker and uses the per-section limit", async () => {
    const appearance = {
      name: "Maya",
      accent_hex: "#B6492E",
      avatar_key: null,
      avatar_url: null,
      coworker_id: 7,
      side_chat_action_path: "/api/v1/app/coworkers/7/chats"
    }
    const fetchSpy = vi.fn(async () =>
      jsonResponse({
        chats: [
          { id: 1, role: "main", title: "Maya", path: "/chats/1" },
          ...Array.from({ length: 11 }, (_, index) => ({ id: index + 2, role: "side", title: `Research ${index + 1}`, path: `/chats/${index + 2}` }))
        ]
      })
    )
    vi.stubGlobal("fetch", fetchSpy)
    const mainChat = chatNav({ id: 1, title: "Maya", agent_appearance: { ...appearance, coworker_chat_role: "main" } })
    renderSidebar([], { groups: [chatGroup({ chats: [mainChat], has_more: true })] })

    expect(screen.queryByText("Research 1")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Expand chats with Maya" }))
    await waitFor(() => expect(screen.getAllByRole("link", { name: /^Research \d+$/ })).toHaveLength(10))
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/coworkers/7/chats", expect.any(Object))
    expect(screen.queryByText("Research 11")).not.toBeInTheDocument()

    expect(screen.getByRole("button", { name: "Show more" })).toBeInTheDocument()
    const showMoreSideChats = screen.getByRole("button", { name: "Show more chats with Maya" })
    expect(showMoreSideChats).toHaveTextContent("More chats")
    expect(showMoreSideChats).toHaveClass("whitespace-nowrap")
    fireEvent.click(showMoreSideChats)
    expect(screen.getAllByRole("link", { name: /^Research \d+$/ })).toHaveLength(11)
    const showFewerSideChats = screen.getByRole("button", { name: "Show fewer chats with Maya" })
    expect(showFewerSideChats).toHaveTextContent("Fewer chats")
    expect(showFewerSideChats).toHaveClass("whitespace-nowrap")
    fireEvent.click(showFewerSideChats)
    expect(screen.getAllByRole("link", { name: /^Research \d+$/ })).toHaveLength(10)
  })

  it("restores each coworker main thread's expanded state and lazy-loads its side chats", async () => {
    const appearance = {
      name: "Maya",
      accent_hex: "#B6492E",
      avatar_key: null,
      avatar_url: null,
      coworker_id: 7,
      coworker_chat_role: "main" as const,
      side_chat_action_path: "/api/v1/app/coworkers/7/chats"
    }
    const chats = [chatNav({ id: 1, title: "Maya", agent_appearance: appearance })]
    const fetchSpy = vi.fn(async () =>
      jsonResponse({
        chats: [
          { id: 1, role: "main", title: "Maya", path: "/chats/1" },
          { id: 2, role: "side", title: "Release research", path: "/chats/2" }
        ]
      })
    )
    vi.stubGlobal("fetch", fetchSpy)
    window.localStorage.setItem(EXPANDED_COWORKER_THREADS_KEY, JSON.stringify([7]))

    const firstView = renderSidebar(chats)
    expect(screen.getByRole("button", { name: "Collapse chats with Maya" })).toHaveAttribute("aria-expanded", "true")
    await waitFor(() => expect(screen.getByRole("link", { name: "Release research" })).toBeInTheDocument())
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/coworkers/7/chats", expect.any(Object))

    fireEvent.click(screen.getByRole("button", { name: "Collapse chats with Maya" }))
    expect(screen.queryByRole("link", { name: "Release research" })).not.toBeInTheDocument()
    expect(JSON.parse(window.localStorage.getItem(EXPANDED_COWORKER_THREADS_KEY) || "null")).toEqual([])

    firstView.unmount()
    renderSidebar(chats)
    expect(screen.getByRole("button", { name: "Expand chats with Maya" })).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByRole("link", { name: "Release research" })).not.toBeInTheDocument()

    window.localStorage.removeItem(EXPANDED_COWORKER_THREADS_KEY)
  })

  it("replaces a lazily loaded pending title with the refreshed sidebar title", async () => {
    const appearance = {
      name: "Maya",
      accent_hex: "#B6492E",
      avatar_key: null,
      avatar_url: null,
      coworker_id: 7,
      side_chat_action_path: "/api/v1/app/coworkers/7/chats"
    }
    const mainChat = chatNav({ id: 1, title: "Maya", agent_appearance: { ...appearance, coworker_chat_role: "main" } })
    vi.stubGlobal(
      "fetch",
      vi.fn(async () =>
        jsonResponse({
          chats: [
            { id: 1, role: "main", title: "Maya", path: "/chats/1" },
            { id: 2, role: "side", title: null, path: "/chats/2" }
          ]
        })
      )
    )
    const { queryClient } = renderSidebar([mainChat])

    fireEvent.click(screen.getByRole("button", { name: "Expand chats with Maya" }))
    expect(await screen.findByRole("link", { name: "New chat" })).toBeInTheDocument()

    const titledSideChat = chatNav({
      id: 2,
      title: "Investigate flaky tests",
      chat_path: "/chats/2",
      agent_appearance: { ...appearance, coworker_chat_role: "side" }
    })
    act(() => {
      queryClient.setQueryData<ChatsIndexPayload>(["chats", "recent"], chatsIndexPayload({ groups: [chatGroup({ chats: [mainChat, titledSideChat] })] }))
    })

    expect(await screen.findByRole("link", { name: "Investigate flaky tests" })).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "New chat" })).not.toBeInTheDocument()
  })

  it("reports side-chat creation errors and restores the action", async () => {
    const onNotice = vi.fn()
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => jsonResponse({ error: { message: "Side chat unavailable" } }, 422))
    )
    renderSidebar(
      [
        chatNav({
          id: 1,
          title: "Maya",
          agent_appearance: {
            name: "Maya",
            accent_hex: "#B6492E",
            avatar_key: null,
            avatar_url: null,
            coworker_id: 7,
            coworker_chat_role: "main",
            side_chat_action_path: "/api/v1/app/coworkers/7/chats"
          }
        })
      ],
      { onNotice }
    )

    const action = screen.getByRole("button", { name: "New side chat with Maya" })
    fireEvent.click(action)

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Side chat unavailable"))
    expect(action).toBeEnabled()
  })

  it("shows a red usage-limit warning for affected chats", () => {
    renderSidebar(
      [
        chatNav({
          id: 1,
          title: "Codex chat",
          effective_chat_provider: "codex"
        })
      ],
      {
        providerAvailability: {
          codex: {
            provider: "codex",
            label: "Codex",
            model: null,
            state: "exhausted",
            open: true,
            usage_exhausted: true,
            retry_after: null,
            reason: "Provider usage limit exhausted.",
            message: "Codex usage limit reached. This item uses Codex until usage resets."
          }
        }
      }
    )

    expect(screen.getByRole("img", { name: /Codex usage limit reached/ })).toBeInTheDocument()
  })

  it("includes provider evidence details in usage warning labels", () => {
    renderSidebar(
      [
        chatNav({
          id: 1,
          title: "Codex chat",
          effective_chat_provider: "codex"
        })
      ],
      {
        providerAvailability: {
          codex: {
            provider: "codex",
            label: "Codex",
            model: "gpt-5.5",
            state: "exhausted",
            open: true,
            usage_exhausted: true,
            retry_after: null,
            reason: "Provider usage limit exhausted.",
            message: "Codex usage limit reached for gpt-5.5.",
            evidence: {
              current: {
                status: "exhausted",
                source: "usage_probe",
                observed_at: "2026-08-04T16:00:00Z",
                provider: "codex",
                account_id: "account-123",
                model: "gpt-5.5",
                http_status: 200
              }
            }
          }
        }
      }
    )

    const warning = screen.getByRole("img", { name: /Evidence: exhausted from usage_probe/ })
    expect(warning).toHaveAttribute("title", expect.stringContaining("scope codex / account account-123 / model gpt-5.5"))
    expect(warning).toHaveAttribute("title", expect.stringContaining("HTTP 200"))
  })

  it("does not highlight a chat as active when the URL is not /chats/:id even if current=true", () => {
    renderSidebar([chatNav({ id: 1, title: "My Chat", current: true })])

    const link = screen.getByRole("link", { name: "My Chat" })
    expect(link).not.toHaveClass("bg-brand/10")
    expect(link.className).not.toMatch(/\b(?:bg|text)-blue-\d{2,3}\b/)
  })

  it("truncates recent chat titles and exposes the full title as a tooltip", () => {
    const title = "Coding: Fix split review diff panes to divide the viewport evenly across a long recent-chat row"
    renderSidebar([chatNav({ id: 1, title })])

    const link = screen.getByRole("link", { name: title })
    expect(link).toHaveAttribute("title", title)
    expect(within(link).getByText(title)).toHaveClass("truncate")
  })

  it("highlights a chat as active when the URL matches /chats/:id", () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData<ChatsIndexPayload>(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 42, title: "Active Chat", chat_path: "/chats/42" })] })]
      })
    )

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/chats/42"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const link = screen.getByRole("link", { name: "Active Chat" })
    expect(link).toHaveClass("bg-brand/10", "text-brand")
    expect(link.className).not.toMatch(/\b(?:bg|text)-blue-\d{2,3}\b/)
  })
})

describe("RecentChatsSidebar repository quick-start", () => {
  it("renders plugin-provided chat groups with their heading and unread state", () => {
    renderSidebar([], {
      groups: [
        chatGroup({
          key: "test-coworkers",
          label: "Coworkers",
          group_by: "plugin",
          group_value: "test-coworkers",
          chats: [chatNav({ id: 7, title: "Research partner", unread: true })]
        })
      ]
    })

    expect(screen.getByRole("heading", { name: "Coworkers" })).toBeInTheDocument()
    const chatLink = screen.getByRole("link", { name: "Research partner" })
    expect(chatLink).toBeInTheDocument()
    expect(within(chatLink).getByText("Research partner")).toHaveClass("font-semibold")
    expect(within(chatLink).getByRole("img", { name: "Unread chat" })).toHaveAccessibleName("Unread chat")
  })

  it("dims read chats and omits the unread indicator from the active chat", () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData<ChatsIndexPayload>(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 42, title: "Active unread", unread: true }), chatNav({ id: 7, title: "Already read", unread: false })] })]
      })
    )

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/chats/42"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(within(screen.getByRole("link", { name: "Active unread" })).queryByRole("img", { name: "Unread chat" })).not.toBeInTheDocument()
    expect(within(screen.getByRole("link", { name: "Already read" })).getByText("Already read")).toHaveClass("text-text-muted")
  })

  it("starts a new chat attached to the repository group", () => {
    const startChat = vi.fn()
    renderSidebar([], {
      groups: [
        chatGroup({
          key: "repository-7",
          label: "acme/widgets",
          repository_id: 7,
          group_by: "repository",
          group_value: "7",
          chats: [chatNav({ id: 1, title: "Repo chat" })]
        })
      ],
      onStartChat: startChat
    })

    fireEvent.click(screen.getByRole("button", { name: "New chat in acme/widgets" }))

    expect(startChat).toHaveBeenCalledWith(7)
  })

  it("starts a repositoryless chat from the General repository group", () => {
    const startChat = vi.fn()
    renderSidebar([], {
      groups: [
        chatGroup({
          key: "general",
          label: "General",
          repository_id: null,
          group_by: "repository",
          group_value: null,
          chats: [chatNav({ id: 1, title: "General chat" })]
        })
      ],
      onStartChat: startChat
    })

    const settingsButton = screen.getByRole("button", { name: "Recent chats settings" })
    const generalQuickStart = screen.getByRole("button", { name: "New chat in General" })
    fireEvent.click(generalQuickStart)

    expect(startChat).toHaveBeenCalledWith(null)
    expect(generalQuickStart).toHaveClass("h-6", "w-6", "p-0")
    expect(settingsButton).toHaveClass("h-6", "w-6", "p-0")
  })
})

describe("RecentChatsSidebar settings", () => {
  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it("filters to unread chats while keeping the open chat in the request", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload()))
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/chats/42"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(await screen.findByRole("button", { name: "Recent chats settings" }))
    fireEvent.click(screen.getByRole("switch", { name: "Unread only" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats?unread_only=1&active_chat_id=42", expect.anything())
    })
    expect(screen.getByRole("switch", { name: "Unread only" })).toHaveAttribute("aria-checked", "true")
  })

  it("includes archived chats when the sidebar setting is enabled", async () => {
    renderSidebar([])
    fireEvent.click(await screen.findByRole("button", { name: "Recent chats settings" }))
    fireEvent.click(screen.getByRole("switch", { name: "Show archived chats" }))

    await waitFor(() => {
      expect(JSON.parse(window.localStorage.getItem("syrus.recent_chats_sidebar.settings") || "{}")).toMatchObject({ show_archived: true })
    })
    expect(screen.getByRole("switch", { name: "Show archived chats" })).toHaveAttribute("aria-checked", "true")
  })

  it("refetches with selected settings and uses the same page size for show more", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path.startsWith("/api/v1/app/chats/more")) {
        return Promise.resolve(jsonResponse({ chats: [], has_more: false }))
      }
      if (path.startsWith("/api/v1/app/chats")) {
        return Promise.resolve(
          jsonResponse(
            chatsIndexPayload({
              groups: [
                chatGroup({
                  chats: [chatNav({ id: 10, title: "First" })],
                  has_more: true
                })
              ]
            })
          )
        )
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("First")
    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))
    fireEvent.click(screen.getByRole("button", { name: /Chats per group/ }))
    fireEvent.click(screen.getByRole("button", { name: "5" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("per_group=5"), expect.anything())
    })

    fireEvent.click(await screen.findByRole("button", { name: "Show more" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("/api/v1/app/chats/more?"), expect.anything())
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("per_group=5"), expect.anything())
    })
  })

  it("hides the empty-group toggle when grouping by date", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload()))

    renderSidebar([])

    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))
    expect(screen.getByRole("switch", { name: /Show empty groups/ })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: /Group by/ }))
    fireEvent.click(screen.getByRole("button", { name: "Date" }))

    await waitFor(() => {
      expect(screen.queryByRole("switch", { name: /Show empty groups/ })).not.toBeInTheDocument()
    })
  })

  it("hides chat type settings when no extra chat types are available", () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ available_chat_types: ["agent"] })))
    renderSidebar([], { availableChatTypes: ["agent"] })

    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))

    expect(screen.queryByRole("button", { name: /Chat type/ })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: /Group by/ }))
    expect(screen.queryByRole("button", { name: "Chat type" })).not.toBeInTheDocument()
  })

  it("filters by chat type checkboxes and normalizes no selection back to all available types", async () => {
    const payload = chatsIndexPayload({ available_chat_types: ["agent", "group"] })
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
    renderSidebar([], { availableChatTypes: ["agent", "group"] })

    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))
    await screen.findByRole("button", { name: /Chat type/ })
    fireEvent.click(screen.getByRole("button", { name: /Chat type/ }))

    const agent = screen.getByRole("checkbox", { name: "Agent chats" })
    const group = screen.getByRole("checkbox", { name: "Group chats" })
    expect(agent).toHaveAttribute("aria-checked", "true")
    expect(group).toHaveAttribute("aria-checked", "true")

    fireEvent.click(group)

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("chat_types=agent"), expect.anything())
    })

    fireEvent.click(agent)

    await waitFor(() => {
      expect(group).toHaveAttribute("aria-checked", "true")
      expect(agent).toHaveAttribute("aria-checked", "true")
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("chat_types=agent%2Cgroup"), expect.anything())
    })
  })

  it("offers chat type grouping only when the chat type feature is visible", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ available_chat_types: ["agent", "external"] })))
    renderSidebar([], { availableChatTypes: ["agent", "external"] })

    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))
    await screen.findByRole("button", { name: /Chat type/ })
    await screen.findByRole("button", { name: /Group by/ })
    fireEvent.click(screen.getByRole("button", { name: /Group by/ }))
    fireEvent.click(screen.getByRole("button", { name: "Chat type" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("group_by=chat_type"), expect.anything())
    })
  })

  it("preserves saved chat type grouping and filters while available chat types load", async () => {
    window.localStorage.setItem(
      SIDEBAR_SETTINGS_KEY,
      JSON.stringify({
        status: "active",
        group_by: "chat_type",
        chat_types: ["agent"],
        sort_by: "last_activity",
        show_empty_groups: true,
        per_group: 10
      })
    )
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ available_chat_types: ["agent", "group"] })))

    renderSidebar([], { availableChatTypes: ["agent", "group"] })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("group_by=chat_type"), expect.anything())
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("chat_types=agent"), expect.anything())
    })

    await waitFor(() => {
      expect(JSON.parse(window.localStorage.getItem(SIDEBAR_SETTINGS_KEY) || "{}")).toMatchObject({
        group_by: "chat_type",
        chat_types: ["agent"]
      })
    })

    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))
    const menu = await screen.findByTestId("recent-chats-settings-menu")
    const chatTypeMenuItem = within(menu)
      .getAllByRole("button")
      .find((button) => button.textContent?.startsWith("Chat type"))
    expect(chatTypeMenuItem).toBeTruthy()
    fireEvent.click(chatTypeMenuItem as HTMLElement)

    expect(screen.getByRole("checkbox", { name: "Agent chats" })).toHaveAttribute("aria-checked", "true")
    expect(screen.getByRole("checkbox", { name: "Group chats" })).toHaveAttribute("aria-checked", "false")
  })

  it("offers agent grouping only when multiple chat agents are configured", async () => {
    const availableAgents = [
      { value: "claude", label: "Claude" },
      { value: "codex", label: "Codex" }
    ]
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ available_agents: availableAgents })))
    renderSidebar([], { availableAgents })

    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))
    fireEvent.click(screen.getByRole("button", { name: /Group by/ }))
    fireEvent.click(screen.getByRole("button", { name: "Agent" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("group_by=agent"), expect.anything())
    })
  })

  it("falls back from saved agent grouping when only one chat agent is configured", async () => {
    window.localStorage.setItem(
      SIDEBAR_SETTINGS_KEY,
      JSON.stringify({
        status: "active",
        group_by: "agent",
        chat_types: [],
        sort_by: "last_activity",
        show_empty_groups: true,
        per_group: 10
      })
    )
    const availableAgents = [{ value: "claude", label: "Claude" }]
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ available_agents: availableAgents })))

    renderSidebar([], { availableAgents })
    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))

    await waitFor(() => {
      expect(screen.getByRole("button", { name: /Group by/ })).toHaveTextContent("Repository")
      expect(JSON.parse(window.localStorage.getItem(SIDEBAR_SETTINGS_KEY) || "{}")).toMatchObject({
        group_by: "repository"
      })
    })
  })

  it("falls back from saved chat type grouping when the feature is no longer visible", async () => {
    window.localStorage.setItem(
      SIDEBAR_SETTINGS_KEY,
      JSON.stringify({
        status: "active",
        group_by: "chat_type",
        chat_types: ["external"],
        sort_by: "last_activity",
        show_empty_groups: true,
        per_group: 10
      })
    )
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ available_chat_types: ["agent"] })))

    renderSidebar([], { availableChatTypes: ["agent"] })
    fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))

    await waitFor(() => {
      expect(screen.getByRole("button", { name: /Group by/ })).toHaveTextContent("Repository")
      expect(JSON.parse(window.localStorage.getItem(SIDEBAR_SETTINGS_KEY) || "{}")).toMatchObject({
        group_by: "repository",
        chat_types: []
      })
    })
  })

  it("renders the desktop settings menu through a right-opening floating portal", () => {
    const restoreMatchMedia = withMatchMedia(true)
    try {
      renderSidebar([])

      fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))

      const nav = screen.getByRole("navigation", { name: "Recent chats" })
      const menu = screen.getByTestId("recent-chats-settings-menu")
      expect(within(nav).queryByText("Status")).not.toBeInTheDocument()
      expect(menu).toHaveClass("w-64")
      expect(menu).not.toHaveClass("fixed")
    } finally {
      restoreMatchMedia()
    }
  })

  it("opens the settings menu full screen on mobile", () => {
    const restoreMatchMedia = withMatchMedia(false)
    try {
      renderSidebar([])

      fireEvent.click(screen.getByRole("button", { name: "Recent chats settings" }))

      const menu = screen.getByTestId("recent-chats-settings-menu")
      expect(menu).toHaveClass("fixed", "inset-0", "h-dvh", "w-screen")
      fireEvent.click(screen.getByRole("button", { name: "Close recent chats settings" }))
      expect(screen.queryByTestId("recent-chats-settings-menu")).not.toBeInTheDocument()
    } finally {
      restoreMatchMedia()
    }
  })

  it("loads more chat groups when the sidebar scrolls near the bottom", async () => {
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
      window.setTimeout(() => callback(0), 0)
      return 1
    })
    vi.stubGlobal("cancelAnimationFrame", vi.fn())
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        chatsIndexPayload({
          groups: [
            chatGroup({
              key: "date-2026-06-26",
              label: "Jun 26, 2026",
              group_by: "date",
              group_value: "2026-06-26",
              chats: [chatNav({ id: 2, title: "Older chat" })]
            })
          ],
          groups_has_more: false,
          groups_next_offset: null
        })
      )
    )
    const scrollContainer = document.createElement("div")
    scrollContainer.style.overflowY = "auto"
    Object.defineProperty(scrollContainer, "scrollHeight", { configurable: true, value: 1000 })
    Object.defineProperty(scrollContainer, "clientHeight", { configurable: true, value: 700 })
    Object.defineProperty(scrollContainer, "scrollTop", { configurable: true, writable: true, value: 10 })
    document.body.appendChild(scrollContainer)

    try {
      const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      queryClient.setQueryData<ChatsIndexPayload>(
        ["chats", "recent"],
        chatsIndexPayload({
          groups: [
            chatGroup({
              key: "date-2026-06-27",
              label: "Today",
              group_by: "date",
              group_value: "2026-06-27",
              chats: [chatNav({ id: 1, title: "Recent chat" })]
            })
          ],
          groups_has_more: true,
          groups_next_offset: 8
        })
      )

      render(
        <QueryClientProvider client={queryClient}>
          <MemoryRouter initialEntries={["/"]}>
            <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
          </MemoryRouter>
        </QueryClientProvider>,
        { container: scrollContainer }
      )

      scrollContainer.dispatchEvent(new Event("scroll"))

      await screen.findByText("Older chat")
      expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("group_offset=8"), expect.anything())
    } finally {
      scrollContainer.remove()
    }
  })

  it("shares loaded chat groups across mounted sidebar instances", async () => {
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
      window.setTimeout(() => callback(0), 0)
      return 1
    })
    vi.stubGlobal("cancelAnimationFrame", vi.fn())
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        chatsIndexPayload({
          groups: [
            chatGroup({
              key: "date-2026-06-26",
              label: "Jun 26, 2026",
              group_by: "date",
              group_value: "2026-06-26",
              chats: [chatNav({ id: 2, title: "Older chat" })]
            })
          ],
          groups_has_more: false,
          groups_next_offset: null
        })
      )
    )
    const desktopScrollContainer = document.createElement("div")
    desktopScrollContainer.style.overflowY = "auto"
    Object.defineProperty(desktopScrollContainer, "scrollHeight", { configurable: true, value: 1000 })
    Object.defineProperty(desktopScrollContainer, "clientHeight", { configurable: true, value: 700 })
    Object.defineProperty(desktopScrollContainer, "scrollTop", { configurable: true, writable: true, value: 10 })
    document.body.appendChild(desktopScrollContainer)

    try {
      const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      queryClient.setQueryData<ChatsIndexPayload>(
        ["chats", "recent"],
        chatsIndexPayload({
          groups: [
            chatGroup({
              key: "date-2026-06-27",
              label: "Today",
              group_by: "date",
              group_value: "2026-06-27",
              chats: [chatNav({ id: 1, title: "Recent chat" })]
            })
          ],
          groups_has_more: true,
          groups_next_offset: 8
        })
      )

      const renderSidebars = (includeMobile: boolean) => (
        <QueryClientProvider client={queryClient}>
          <MemoryRouter initialEntries={["/"]}>
            <div data-testid="desktop-sidebar">
              <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
            </div>
            {includeMobile ? (
              <div data-testid="mobile-drawer">
                <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
              </div>
            ) : null}
          </MemoryRouter>
        </QueryClientProvider>
      )

      const { rerender } = render(renderSidebars(false), { container: desktopScrollContainer })

      expect(await within(screen.getByTestId("desktop-sidebar")).findByText("Older chat")).toBeInTheDocument()
      expect(fetchSpy).toHaveBeenCalledTimes(1)

      rerender(renderSidebars(true))

      expect(await within(screen.getByTestId("mobile-drawer")).findByText("Older chat")).toBeInTheDocument()
      expect(fetchSpy).toHaveBeenCalledTimes(1)
    } finally {
      desktopScrollContainer.remove()
    }
  })

  it("does not loop automatic group loading after a failed page request", async () => {
    const frames = new Map<number, FrameRequestCallback>()
    let nextFrame = 0
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
      frames.set(++nextFrame, callback)
      return nextFrame
    })
    vi.stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id))
    async function paint() {
      await act(async () => {
        const pending = Array.from(frames.values())
        frames.clear()
        pending.forEach((callback) => callback(performance.now()))
      })
    }
    const fetchSpy = vi.spyOn(window, "fetch").mockRejectedValue(new Error("Network failed"))
    const scrollContainer = document.createElement("div")
    scrollContainer.style.overflowY = "auto"
    Object.defineProperty(scrollContainer, "scrollHeight", { configurable: true, value: 1000 })
    Object.defineProperty(scrollContainer, "clientHeight", { configurable: true, value: 700 })
    Object.defineProperty(scrollContainer, "scrollTop", { configurable: true, writable: true, value: 10 })
    document.body.appendChild(scrollContainer)

    try {
      const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      queryClient.setQueryData<ChatsIndexPayload>(
        ["chats", "recent"],
        chatsIndexPayload({
          groups: [
            chatGroup({
              key: "date-2026-06-27",
              label: "Today",
              group_by: "date",
              group_value: "2026-06-27",
              chats: [chatNav({ id: 1, title: "Recent chat" })]
            })
          ],
          groups_has_more: true,
          groups_next_offset: 8
        })
      )

      render(
        <QueryClientProvider client={queryClient}>
          <MemoryRouter initialEntries={["/"]}>
            <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
          </MemoryRouter>
        </QueryClientProvider>,
        { container: scrollContainer }
      )

      await paint()
      expect(fetchSpy).toHaveBeenCalledTimes(1)
      // Give the post-failure layout check a chance to retry without a scroll.
      await paint()
      expect(fetchSpy).toHaveBeenCalledTimes(1)

      fireEvent.scroll(scrollContainer)
      await paint()
      expect(fetchSpy).toHaveBeenCalledTimes(2)
    } finally {
      scrollContainer.remove()
    }
  })
})

describe("RecentChatsSidebar group chat icon", () => {
  it("shows a group icon for a group chat", () => {
    renderSidebar([chatNav({ id: 1, title: "Hello World Test", conversation_kind: "group" })])

    expect(screen.getByTestId("group-chat-icon")).toBeInTheDocument()
  })

  it("does not show a group icon for a direct chat", () => {
    renderSidebar([chatNav({ id: 1, title: "Direct Chat", conversation_kind: "direct" })])

    expect(screen.queryByTestId("group-chat-icon")).not.toBeInTheDocument()
  })

  it("does not show a group icon when conversation_kind is undefined", () => {
    renderSidebar([chatNav({ id: 1, title: "Legacy Chat" })])

    expect(screen.queryByTestId("group-chat-icon")).not.toBeInTheDocument()
  })
})

describe("RecentChatsSidebar goal marker", () => {
  it("marks chats with active or paused goals", () => {
    renderSidebar([
      chatNav({ id: 1, title: "Active Goal Chat", active_goal: chatGoal({ status: "active" }) }),
      chatNav({ id: 2, title: "Paused Goal Chat", active_goal: chatGoal({ id: 2, status: "paused" }) }),
      chatNav({ id: 3, title: "Completed Goal Chat", active_goal: chatGoal({ id: 3, status: "completed" }) }),
      chatNav({ id: 4, title: "No Goal Chat", active_goal: null })
    ])

    const markers = screen.getAllByTestId("chat-goal-marker")
    expect(markers).toHaveLength(2)
    expect(markers[1]).toHaveClass("opacity-60")
    expect(screen.queryByTitle("Active goal")).not.toBeInTheDocument()
  })
})

describe("RecentChatsSidebar action and marker slot", () => {
  afterEach(() => {
    window.localStorage.removeItem(SIDEBAR_SETTINGS_KEY)
  })

  it("renders Job combinations without an unread dot and shows the indicator popover", () => {
    renderSidebar([
      chatNav({
        unread: true,
        turn_in_flight: true,
        active_goal: chatGoal({ prompt: "Ship the sidebar" }),
        pending_proposal_count: 2,
        scratchpad_items_count: 3,
        job_summary: {
          active_count: 2,
          outcome: "failed",
          epics: {
            "9": {
              id: 9,
              slug: "EPIC-9",
              title: "Sidebar polish",
              total: 5,
              state_counts: { implemented: 1, approved: 1, running: 3 },
              needs_attention: false
            }
          },
          jobs: [
            {
              id: 41,
              epic_id: 9,
              slug: "JOB-41",
              state: "running",
              step: "implement",
              group: "running",
              started_at: new Date(Date.now() - 120_000).toISOString(),
              app_path: "/jobs/41"
            },
            { id: 42, slug: "JOB-42", state: "failed", step: "implement", group: "failed", app_path: "/jobs/42" }
          ]
        }
      })
    ])
    expect(screen.getByText("Chat")).toHaveClass("font-semibold")
    expect(screen.getByTestId("job-running-marker")).toBeInTheDocument()
    expect(screen.getByTestId("job-failed-marker")).toBeInTheDocument()
    expect(screen.getByTestId("job-running-count")).toHaveTextContent("2")
    expect(screen.queryByTitle("Chat turn active")).not.toBeInTheDocument()
    fireEvent.mouseEnter(screen.getByRole("link", { name: "Chat" }))
    const popover = screen.getByTestId("recent-chat-indicator-popover")
    expect(within(popover).getByText("Agent replying")).toBeInTheDocument()
    expect(within(popover).getByRole("link", { name: "EPIC-9" })).toBeInTheDocument()
    expect(within(popover).getByText("Sidebar polish")).toBeInTheDocument()
    expect(within(popover).getByText("2/5 progressed")).toBeInTheDocument()
    expect(within(popover).queryByRole("link", { name: "JOB-41" })).not.toBeInTheDocument()
    fireEvent.click(within(popover).getByRole("button", { name: "Expand Jobs in EPIC-9" }))
    expect(within(popover).getByRole("link", { name: "JOB-41" })).toBeInTheDocument()
    expect(within(popover).getByText("Active")).toBeInTheDocument()
    expect(within(popover).queryByText(/Ship the sidebar/)).not.toBeInTheDocument()
    expect(within(popover).getByText("2 pending actions")).toBeInTheDocument()
    expect(within(popover).getByText("3 entries")).toBeInTheDocument()
  })

  it("opens the indicator only from its marker on touch devices", () => {
    const restoreMatchMedia = withMatchMedia(false)
    try {
      renderSidebar([
        chatNav({
          job_summary: {
            active_count: 1,
            outcome: "ready",
            epics: {},
            jobs: [{ id: 41, slug: "JOB-41", state: "running", step: "implement", group: "running", app_path: "/jobs/41" }]
          }
        })
      ])

      const marker = screen.getByTestId("job-running-marker")
      const reference = within(screen.getByRole("link", { name: "Chat" })).getByRole("button", { expanded: false })
      const markerSlot = screen.getByTestId("recent-chat-marker-slot")
      expect(reference).toHaveAttribute("aria-expanded", "false")
      // The 44px touch target must not set the row height (regression: a
      // 44px slot doubled every sidebar row on mobile).
      expect(markerSlot).toHaveClass("h-6", "min-w-6", "justify-center")
      expect(markerSlot).not.toHaveClass("h-11")
      expect(reference).toHaveClass("relative", "h-full", "w-full", "items-center", "justify-center", "after:absolute", "after:-inset-2.5")
      const row = screen.getByRole("link", { name: "Chat" })
      fireEvent.mouseEnter(row)
      expect(screen.queryByTestId("recent-chat-indicator-popover")).not.toBeInTheDocument()

      fireEvent.mouseEnter(reference)
      expect(screen.queryByTestId("recent-chat-indicator-popover")).not.toBeInTheDocument()

      fireEvent.pointerDown(reference)
      fireEvent.focus(reference)
      expect(screen.getByTestId("recent-chat-indicator-popover")).toBeInTheDocument()

      fireEvent.click(marker)
      expect(screen.getByTestId("recent-chat-indicator-popover")).toBeInTheDocument()
      expect(reference).toHaveAttribute("aria-expanded", "true")
      expect(screen.getByTestId("location")).toHaveTextContent("/")

      fireEvent.pointerDown(reference)
      fireEvent.click(marker)
      expect(screen.queryByTestId("recent-chat-indicator-popover")).not.toBeInTheDocument()
    } finally {
      restoreMatchMedia()
    }
  })

  it("keeps the portaled popover interactive across pointer and focus transitions", () => {
    vi.useFakeTimers()
    try {
      renderSidebar([
        chatNav({
          job_summary: {
            active_count: 1,
            outcome: null,
            epics: {},
            jobs: [{ id: 41, slug: "JOB-41", state: "running", step: "implement", group: "running", app_path: "/jobs/41" }]
          }
        })
      ])
      const reference = within(screen.getByRole("link", { name: "Chat" })).getByRole("button", { expanded: false })
      fireEvent.mouseEnter(reference)
      const popover = screen.getByTestId("recent-chat-indicator-popover")
      const jobLink = within(popover).getByRole("link", { name: "JOB-41" })

      fireEvent.mouseLeave(reference)
      fireEvent.mouseEnter(popover)
      act(() => vi.advanceTimersByTime(150))
      expect(popover).toBeInTheDocument()

      fireEvent.focus(reference)
      expect(screen.getByTestId("recent-chat-marker-slot")).not.toHaveClass("group-focus-within/recent-chat:invisible")
      fireEvent.blur(reference, { relatedTarget: jobLink })
      fireEvent.focus(jobLink)
      act(() => vi.advanceTimersByTime(150))
      expect(jobLink).toBeInTheDocument()
      fireEvent.click(jobLink)
      expect(screen.getByTestId("location")).toHaveTextContent("/jobs/41")
    } finally {
      vi.useRealTimers()
    }
  })

  it("bounds a 25-Job standalone region and keeps every Job navigable", () => {
    const jobs = Array.from({ length: 25 }, (_, index) => ({
      id: index + 1,
      slug: `JOB-${index + 1}`,
      state: "running",
      step: "implement",
      group: "running" as const,
      app_path: `/jobs/${index + 1}`
    }))
    renderSidebar([chatNav({ job_summary: { active_count: jobs.length, outcome: null, jobs, epics: {} } })])

    fireEvent.mouseEnter(within(screen.getByRole("link", { name: "Chat" })).getByRole("button", { expanded: false }))

    const popover = screen.getByTestId("recent-chat-indicator-popover")
    expect(popover).toHaveClass("max-h-[33dvh]", "overflow-y-auto", "overscroll-contain")
    expect(within(popover).getByRole("link", { name: "JOB-25" })).toBeInTheDocument()
  })

  it("shows standalone landing activity with its step, elapsed time and a single moving arrow per indicator", () => {
    renderSidebar([
      chatNav({
        job_summary: {
          active_count: 0,
          outcome: "ready",
          epics: {},
          jobs: [
            {
              id: 9,
              slug: "JOB-9",
              state: "approved",
              group: "ready",
              app_path: "/jobs/9",
              work_status: { state: "approved", effective_state: "landing", outcome: null },
              started_at: new Date(Date.now() - 120_000).toISOString(),
              step: "auto_merge"
            }
          ]
        }
      })
    ])
    const marker = screen.getByTestId("job-ready-marker")
    expect(marker.querySelector('[data-work-motion="dock"]')).toBeInTheDocument()
    fireEvent.mouseEnter(within(screen.getByRole("link", { name: "Chat" })).getByRole("button", { expanded: false }))
    const popover = screen.getByTestId("recent-chat-indicator-popover")
    expect(within(popover).getByRole("img", { name: "Landing" })).toBeInTheDocument()
    expect(within(popover).getByText("auto merge")).toBeInTheDocument()
    expect(within(popover).getByText(/2 minutes/)).toBeInTheDocument()
    expect(popover.querySelectorAll('[data-work-motion="dock"]')).toHaveLength(1)
    expect(popover.querySelector('[data-work-motion="fade"]')).toBeNull()
  })

  it("groups Epics within mixed status sections and expands only attention-needed work by default", () => {
    const epic = (id: number, slug: string, title: string, stateCounts: Record<string, number>, needsAttention = false) => ({
      id,
      slug,
      title,
      total: Object.values(stateCounts).reduce((sum, count) => sum + count, 0),
      state_counts: stateCounts,
      needs_attention: needsAttention
    })
    const healthy = epic(10, "EPIC-10", "Quiet work", { running: 2, implemented: 1 })
    const attention = epic(11, "EPIC-11", "Needs attention", { running: 1, approved: 1 }, true)
    const ready = epic(12, "EPIC-12", "Ready work", { merged: 1, landing: 1, no_change_needed: 1, running: 1 })
    const actionableRunning = epic(13, "EPIC-13", "Actionable running work", { running: 1 }, true)
    renderSidebar([
      chatNav({
        job_summary: {
          active_count: 4,
          outcome: "failed",
          epics: {
            "10": healthy,
            "11": attention,
            "12": ready,
            "13": actionableRunning
          },
          jobs: [
            { id: 1, epic_id: 10, slug: "JOB-1", state: "running", step: "prepare", group: "running", app_path: "/jobs/1" },
            { id: 2, epic_id: 10, slug: "JOB-2", state: "running", step: "grader", group: "running", app_path: "/jobs/2" },
            { id: 3, slug: "JOB-3", state: "running", step: "implement", group: "running", app_path: "/jobs/3" },
            { id: 7, epic_id: 13, slug: "JOB-7", state: "running", step: "review", group: "running", app_path: "/jobs/7" },
            { id: 4, epic_id: 11, slug: "JOB-4", state: "failed", step: "grader", group: "failed", app_path: "/jobs/4" },
            { id: 5, epic_id: 12, slug: "JOB-5", state: "implemented", group: "ready", app_path: "/jobs/5" },
            { id: 6, slug: "JOB-6", state: "implemented", group: "ready", app_path: "/jobs/6" }
          ]
        }
      })
    ])

    fireEvent.mouseEnter(within(screen.getByRole("link", { name: "Chat" })).getByRole("button", { expanded: false }))
    const popover = screen.getByTestId("recent-chat-indicator-popover")
    expect(within(popover).getAllByText("EPIC-10")).toHaveLength(1)
    expect(within(popover).getByRole("link", { name: "JOB-3" })).toBeInTheDocument()
    expect(within(popover).queryByRole("link", { name: "JOB-1" })).not.toBeInTheDocument()
    expect(within(popover).getByRole("link", { name: "JOB-7" })).toBeInTheDocument()
    expect(within(popover).getByRole("link", { name: "JOB-4" })).toBeInTheDocument()
    expect(within(popover).queryByRole("link", { name: "JOB-5" })).not.toBeInTheDocument()
    expect(within(popover).getByRole("link", { name: "JOB-6" })).toBeInTheDocument()
    expect(within(popover).getByRole("img", { name: "Awaiting review" })).toBeInTheDocument()
    expect(within(popover).getByRole("img", { name: "Failed" })).toBeInTheDocument()
    const readyProgress = within(screen.getByTestId("epic-job-group-12")).getByLabelText(/Merged · 1 of 4, Landing · 1 of 4, No change needed · 1 of 4/)
    const segments = readyProgress.querySelectorAll("span[style*='width']")
    expect(segments).toHaveLength(4)
    expect(segments[0]).toHaveStyle({ width: "25%", backgroundColor: "var(--color-success)" })
    expect(segments[1]).toHaveStyle({ width: "25%", backgroundColor: "var(--color-info)" })
    expect(within(screen.getByTestId("epic-job-group-12")).getByText("3/4 progressed")).toBeInTheDocument()
  })

  it("rolls Job activity and worst outcome into a collapsed group", () => {
    renderSidebar([], {
      groups: [
        chatGroup({
          key: "repository-7",
          label: "acme/widgets",
          chats: [
            chatNav({
              id: 1,
              job_summary: {
                active_count: 1,
                outcome: "ready",
                jobs: [{ id: 1, slug: "JOB-1", state: "running", group: "running", app_path: "/jobs/1" }],
                epics: {}
              }
            }),
            chatNav({
              id: 2,
              job_summary: {
                active_count: 2,
                outcome: "failed",
                epics: {},
                jobs: [
                  { id: 1, slug: "JOB-1", state: "running", group: "running", app_path: "/jobs/1" },
                  { id: 2, slug: "JOB-2", state: "running", group: "running", app_path: "/jobs/2" },
                  { id: 3, slug: "JOB-3", state: "failed", group: "failed", app_path: "/jobs/3" }
                ]
              }
            })
          ]
        })
      ]
    })
    fireEvent.click(screen.getByRole("button", { name: /acme\/widgets/i }))
    expect(screen.getByTestId("job-running-marker")).toBeInTheDocument()
    expect(screen.getByTestId("job-failed-marker")).toBeInTheDocument()
    expect(screen.getByTestId("job-running-count")).toHaveTextContent("2")
    expect(screen.queryByTestId("job-ready-marker")).not.toBeInTheDocument()
  })

  it("hides owner-only actions from a group member", () => {
    renderSidebar([chatNav({ current_user_id: 2, user_id: 1, conversation_kind: "group" })])
    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Chat" }))

    expect(screen.queryByRole("button", { name: "Pin" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Archive Chat" })).not.toBeInTheDocument()
  })

  it("labels archived chats and prevents opening their removed workspace", () => {
    renderSidebar([chatNav({ id: 7, title: "Past planning", archived_at: "2026-11-14T12:00:00Z" })])

    const archived = screen.getByRole("link", { name: "Past planning" })
    expect(archived).toHaveAttribute("aria-disabled", "true")
    expect(archived).toHaveTextContent("Past planning")
    expect(archived).not.toHaveTextContent("Archived")
    expect(screen.queryByTestId("recent-chat-marker-slot")).not.toBeInTheDocument()
    expect(screen.getByText("Archived")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Chat actions for Past planning" })).not.toBeInTheDocument()

    fireEvent.click(archived)
    expect(screen.getByTestId("location")).toHaveTextContent("/")
  })

  it("opens the restored side conversation from a disabled archive row and refreshes recent chats", async () => {
    const chat = chatNav({
      id: 7,
      title: "Past planning",
      archived_at: "2026-11-14T12:00:00Z",
      agent_appearance: { name: "Maya", accent_hex: "#B6492E", avatar_key: null, avatar_url: null, coworker_id: 7, coworker_chat_role: "side" }
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/7/unarchive" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ chat: { ...chat, archived_at: null } }))
      }
      return Promise.resolve(jsonResponse(chatsIndexPayload({ groups: [] })))
    })
    renderSidebar([
      chat,
      chatNav({ id: 8, user_id: 2, archived_at: chat.archived_at }),
      chatNav({ id: 9, independently_archivable: false, archived_at: chat.archived_at })
    ])
    expect(screen.getByRole("link", { name: "Past planning" })).toHaveAttribute("aria-disabled", "true")
    fireEvent.click(screen.getByRole("button", { name: "Unarchive" }))
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/chats/7"))
    await waitFor(() => expect(screen.queryByText("Archived")).not.toBeInTheDocument())
  })

  it("omits Archive Chat from the coworker main menu", async () => {
    renderSidebar([
      chatNav({
        title: "Maya",
        agent_appearance: { name: "Maya", accent_hex: "#B6492E", avatar_key: null, avatar_url: null, coworker_id: 7, coworker_chat_role: "main" }
      })
    ])
    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Maya" }))
    expect(await screen.findByText("CHAT-1")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Archive Chat" })).not.toBeInTheDocument()
  })

  it("keeps a newly archived chat listed when archived chats are shown", async () => {
    window.localStorage.setItem(SIDEBAR_SETTINGS_KEY, JSON.stringify({ show_archived: true }))
    let archived = false
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/7" && init?.method === "DELETE") {
        archived = true
        return Promise.resolve(jsonResponse({ message: "Chat archived." }))
      }
      if (path.startsWith("/api/v1/app/chats?include_archived=1")) {
        return Promise.resolve(
          jsonResponse(
            chatsIndexPayload({
              groups: [
                chatGroup({
                  chats: [chatNav({ id: 7, title: "Past planning", archived_at: archived ? "2026-11-14T12:00:00Z" : null })]
                })
              ]
            })
          )
        )
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("link", { name: "Past planning" })).not.toHaveAttribute("aria-disabled", "true")
    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Past planning" }))
    fireEvent.click(screen.getByRole("button", { name: "Archive Chat" }))
    fireEvent.click(screen.getByRole("button", { name: "Archive" }))

    await waitFor(() => expect(screen.getByRole("link", { name: "Past planning" })).toHaveAttribute("aria-disabled", "true"))
    expect(screen.getByText("Archived")).toBeInTheDocument()
    expect(fetchSpy.mock.calls.filter(([input]) => String(input).startsWith("/api/v1/app/chats?include_archived=1"))).toHaveLength(2)
  })

  it("uses the same fixed-width slot for section controls, markers, and row actions", () => {
    renderSidebar([], {
      groups: [
        chatGroup({
          key: "repository-7",
          label: "acme/widgets",
          repository_id: 7,
          group_by: "repository",
          group_value: "7",
          chats: [
            chatNav({
              id: 1,
              title: "Busy unread chat",
              active_goal: chatGoal(),
              coding_checkout_uncommitted: true,
              pending_proposal_count: 1,
              scratchpad_items_count: 1,
              turn_in_flight: true,
              unread: true
            })
          ]
        })
      ],
      onStartChat: vi.fn()
    })

    const headerSlots = screen.getAllByTestId("recent-chat-header-action-slot")
    const markerSlot = screen.getByTestId("recent-chat-marker-slot")
    const actionSlot = screen.getByTestId("recent-chat-action-slot")

    expect(headerSlots.length).toBeGreaterThanOrEqual(2)
    headerSlots.forEach((slot) => expect(slot).toHaveClass("h-6", "w-6", "items-center", "justify-center"))
    expect(headerSlots.find((slot) => within(slot).queryByRole("button", { name: "New chat in acme/widgets" }))?.closest("h2")).toHaveClass("pr-2")
    expect(markerSlot).toHaveClass("h-6", "min-w-6", "items-center", "justify-end", "pr-[0.3125rem]")
    expect(actionSlot).toHaveClass("right-2", "top-1/2", "-translate-y-1/2")
    expect(within(actionSlot).getByRole("button")).toHaveClass("h-6", "w-6")
    expect(screen.getByTestId("agent-replying-marker")).toHaveClass("h-3.5", "w-3.5", "items-center", "justify-center")
    expect(screen.getByTestId("chat-goal-marker")).toHaveClass("h-3.5", "w-3.5", "items-center", "justify-center")
    expect(markerSlot.querySelector(".flex.items-center.gap-1")).toBeInTheDocument()
    expect(markerSlot.firstElementChild).not.toHaveClass("absolute")
  })

  it("replaces markers with the actions button while the row menu is open", () => {
    renderSidebar([chatNav({ id: 7, title: "Roadmap sync", active_goal: chatGoal(), unread: true })])

    const markerSlot = screen.getByTestId("recent-chat-marker-slot")
    const trigger = screen.getByRole("button", { name: "Chat actions for Roadmap sync" })

    expect(markerSlot).not.toHaveClass("invisible")
    expect(screen.getByRole("link", { name: "Roadmap sync" })).toContainElement(markerSlot)

    fireEvent.click(trigger)

    expect(markerSlot).toHaveClass("invisible")
    expect(markerSlot).not.toHaveClass("hidden")
    expect(trigger).toHaveClass("opacity-100")
    expect(trigger).toHaveAttribute("aria-expanded", "true")
  })
})

describe("RecentChatsSidebar drag-over blink and navigate", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  it("dragenter on a chat row marks that chat as blinking", () => {
    renderSidebar([chatNav({ id: 1, title: "Drag Target" })])

    const chatLink = screen.getByRole("link", { name: "Drag Target" })
    const chatRow = chatLink.parentElement!

    fireEvent.dragEnter(chatRow)

    expect(chatRow.className).toContain("animate-drag-blink")
  })

  it("dragleave from a chat row cancels the pending navigation", () => {
    const closeSpy = vi.fn()
    renderSidebar([chatNav({ id: 1, title: "Drag Target", chat_path: "/chats/1" })], { onCloseDrawer: closeSpy })

    const chatLink = screen.getByRole("link", { name: "Drag Target" })
    const chatRow = chatLink.parentElement!

    fireEvent.dragEnter(chatRow)
    // Leave the row entirely (relatedTarget is null — cursor left the element)
    fireEvent.dragLeave(chatRow, { relatedTarget: null })

    act(() => {
      vi.advanceTimersByTime(1000)
    })

    // Location stays at "/" because navigation was cancelled
    expect(screen.getByTestId("location")).toHaveTextContent("/")
    expect(closeSpy).not.toHaveBeenCalled()
  })

  it("navigates to the chat after holding 1000ms and calls onCloseDrawer", () => {
    const closeSpy = vi.fn()
    renderSidebar([chatNav({ id: 1, title: "Drag Target", chat_path: "/chats/1" })], { onCloseDrawer: closeSpy })

    const chatLink = screen.getByRole("link", { name: "Drag Target" })
    const chatRow = chatLink.parentElement!

    fireEvent.dragEnter(chatRow)

    expect(screen.getByTestId("location")).toHaveTextContent("/")

    act(() => {
      vi.advanceTimersByTime(1000)
    })

    expect(screen.getByTestId("location")).toHaveTextContent("/chats/1")
    expect(closeSpy).toHaveBeenCalledTimes(1)
  })
})

describe("RecentChatsSidebar auto-scroll during drag", () => {
  let scrollContainer: HTMLDivElement

  beforeEach(() => {
    scrollContainer = document.createElement("div")
    scrollContainer.style.overflowY = "auto"
    document.body.appendChild(scrollContainer)
  })

  afterEach(() => {
    scrollContainer.remove()
  })

  it("dragover near the top triggers scrollBy upward", () => {
    vi.spyOn(scrollContainer, "getBoundingClientRect").mockReturnValue({
      top: 0,
      bottom: 300,
      left: 0,
      right: 200,
      height: 300,
      width: 200,
      x: 0,
      y: 0,
      toJSON: vi.fn()
    } as DOMRect)
    // JSDOM does not implement scrollBy as an own property; define it so it can be observed.
    const scrollBy = vi.fn()
    Object.defineProperty(scrollContainer, "scrollBy", { value: scrollBy, writable: true, configurable: true })

    // Stub requestAnimationFrame globally before the event fires so the callback is captured.
    let capturedCallback: FrameRequestCallback | null = null
    vi.stubGlobal("requestAnimationFrame", (cb: FrameRequestCallback) => {
      capturedCallback = cb
      return 1
    })

    renderSidebar([chatNav({ id: 1, title: "Scroll Target" })], { renderOptions: { container: scrollContainer } })

    const nav = screen.getByRole("navigation", { name: "Recent chats" })
    // JSDOM does not implement DragEvent, so fireEvent.dragOver produces an event
    // whose clientY is undefined. Dispatch a MouseEvent (type "dragover") instead:
    // React's onDragOver intercepts it identically and MouseEvent correctly carries clientY.
    // clientY: 30 → relY = 30 - rect.top (0) = 30, which is < 60 (top edge zone)
    nav.parentElement!.dispatchEvent(new MouseEvent("dragover", { bubbles: true, cancelable: true, clientY: 30 }))

    // Invoke the captured RAF callback once to trigger one scrollBy call
    expect(capturedCallback).not.toBeNull()
    if (capturedCallback)
      act(() => {
        ;(capturedCallback as FrameRequestCallback)(0)
      })

    expect(scrollBy).toHaveBeenCalledWith(0, -8)
  })
})

describe("RecentChatsSidebar mark-as-read/unread label", () => {
  it("shows 'Mark as read' for an unread chat", () => {
    renderSidebar([chatNav({ id: 1, title: "Unread Chat", unread: true })])

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Unread Chat" }))

    expect(screen.getByRole("button", { name: "Mark as read" })).toBeInTheDocument()
  })

  it("shows 'Mark as unread' for a read chat", () => {
    renderSidebar([chatNav({ id: 1, title: "Read Chat", unread: false })])

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Read Chat" }))

    expect(screen.getByRole("button", { name: "Mark as unread" })).toBeInTheDocument()
  })
})

describe("RecentChatsSidebar group chat ownership", () => {
  it("hides shared pin and delete actions from non-owner participants", () => {
    renderSidebar([chatNav({ id: 1, title: "Shared chat", conversation_kind: "group", current_user_id: 2, user_id: 1 })])

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Shared chat" }))

    expect(screen.queryByRole("button", { name: "Pin" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Archive Chat" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Mark as unread" })).toBeInTheDocument()
  })
})

describe("RecentChatsSidebar bookmarks menu", () => {
  function renderWithBookmarks(bookmarks: ChatBookmark[], chatId = 1) {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData<ChatsIndexPayload>(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: chatId, title: "Chat With Bookmarks" })] })]
      })
    )
    queryClient.setQueryData(["chat-bookmarks", String(chatId), ""], { bookmarks })

    const view = render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )
    return { ...view, queryClient }
  }

  it("wraps bookmark list in a scrollable container when there are more than 6 bookmarks", () => {
    const bookmarks = Array.from({ length: 7 }, (_, i): ChatBookmark => ({
      id: i + 1,
      label: `Bookmark ${i + 1}`,
      chat_message_id: i + 100
    }))
    renderWithBookmarks(bookmarks)

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Chat With Bookmarks" }))

    const firstLink = screen.getByRole("link", { name: "Bookmark 1" })
    const scrollContainer = firstLink.closest("div")
    expect(scrollContainer).toHaveClass("overflow-y-auto")
    expect(scrollContainer).toHaveClass("max-h-48")
  })

  it("renders a divider between the bookmark area and the Pin button when there are bookmarks", () => {
    renderWithBookmarks([{ id: 1, label: "A bookmark", chat_message_id: 10 }])

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Chat With Bookmarks" }))

    const pinButton = screen.getByRole("button", { name: /pin/i })
    expect(pinButton.previousElementSibling).toHaveClass("border-t")
  })

  it("renders a divider between the bookmark area and the Pin button when there are no bookmarks", () => {
    renderWithBookmarks([])

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Chat With Bookmarks" }))

    const pinButton = screen.getByRole("button", { name: /pin/i })
    expect(pinButton.previousElementSibling).toHaveClass("border-t")
  })

  it("keeps a broadcast bookmark visible after the active chat payload is replaced", () => {
    const { queryClient } = renderWithBookmarks([], 1)
    queryClient.setQueryData(["chats", "1", ""], { bookmarks: [] } as unknown as ChatPayload)

    applyAppEvent(queryClient, {
      type: "chat_updated",
      resource: "chat",
      id: 1,
      payload: {
        action: "upsert_bookmark",
        bookmark: { id: 8, label: "Resolved bookmark", chat_message_id: 14, anchor_message_id: 21 }
      }
    })
    queryClient.setQueryData(["chats", "1", ""], { bookmarks: [] } as unknown as ChatPayload)

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Chat With Bookmarks" }))

    expect(screen.getByRole("link", { name: "Resolved bookmark" })).toHaveAttribute("href", "/chats/1#message-21")
  })

  it("loads uncached bookmarks from the dedicated endpoint once", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        bookmarks: [{ id: 9, label: "Loaded bookmark", chat_message_id: 30, anchor_message_id: 31 }]
      })
    )
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData<ChatsIndexPayload>(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 2, title: "Uncached chat" })] })]
      })
    )
    queryClient.setQueryData(["chats", "2", ""], { bookmarks: [] } as unknown as ChatPayload)

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Uncached chat" }))

    expect(await screen.findByRole("link", { name: "Loaded bookmark" })).toHaveAttribute("href", "/chats/2#message-31")
    expect(fetchSpy).toHaveBeenCalledTimes(1)
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/2/bookmarks", expect.anything())
    fetchSpy.mockRestore()
  })
})

describe("RecentChatsSidebar overflow menu slug", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("shows a copyable CHAT-<id> slug without a hover preview popup", async () => {
    const clipboardWrite = vi.fn().mockResolvedValue(undefined)
    Object.assign(navigator, { clipboard: { writeText: clipboardWrite } })
    const fetchSpy = vi.spyOn(window, "fetch")

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData<ChatsIndexPayload>(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 42, title: "Roadmap sync" })] })]
      })
    )

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Roadmap sync" }))

    const copySlugButton = screen.getByRole("button", { name: "Copy CHAT-42 to clipboard" })
    expect(copySlugButton).toHaveTextContent("CHAT-42")

    fireEvent.click(copySlugButton)
    await waitFor(() => expect(clipboardWrite).toHaveBeenCalledWith("CHAT-42"))

    fireEvent.mouseEnter(copySlugButton)
    fireEvent.mouseEnter(copySlugButton.parentElement!)
    expect(screen.queryByText("See more")).not.toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => typeof input === "string" && input.includes("/preview"))).toBe(false)
  })

  it("renders the dropdown through a portal outside the sidebar navigation so flip/shift can escape its clipping ancestor", () => {
    renderSidebar([chatNav({ id: 7, title: "Roadmap sync" })])

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Roadmap sync" }))

    const nav = screen.getByRole("navigation", { name: "Recent chats" })
    const renameButton = screen.getByRole("button", { name: "Rename" })
    expect(within(nav).queryByRole("button", { name: "Rename" })).not.toBeInTheDocument()
    expect(renameButton).toBeInTheDocument()
    expect(renameButton.closest("div.z-50")).not.toBeNull()
  })

  it("does not close the dropdown when a pointerdown event targets its portaled content", () => {
    renderSidebar([chatNav({ id: 7, title: "Roadmap sync" })])

    const trigger = screen.getByRole("button", { name: "Chat actions for Roadmap sync" })
    fireEvent.click(trigger)
    expect(trigger).toHaveAttribute("aria-expanded", "true")

    // Regression guard: the dropdown now renders through a FloatingPortal, so
    // a pointerdown on its content is outside the trigger's own DOM subtree.
    // Without wiring that portal ref into the outside-pointer check, this
    // would be (wrongly) treated as an outside click and close the menu.
    fireEvent.pointerDown(screen.getByRole("button", { name: "Copy CHAT-7 to clipboard" }))

    expect(trigger).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByRole("button", { name: "Rename" })).toBeInTheDocument()
  })
})

function chatNav(overrides: Partial<ChatNavRecord> = {}): ChatNavRecord {
  return {
    id: 1,
    current_user_id: 1,
    user_id: 1,
    title: "Chat",
    title_pending: false,
    pinned: false,
    chat_path: `/chats/${overrides.id ?? 1}`,
    repository: null,
    pending_proposal_count: 0,
    scratchpad_items_count: 0,
    current: false,
    last_message_at: "2026-06-27T12:00:00Z",
    unread: false,
    created_at: "2026-06-27T12:00:00Z",
    updated_at: "2026-06-27T12:00:00Z",
    ...overrides
  }
}

function chatGoal(overrides: Partial<ChatGoal> = {}): ChatGoal {
  return {
    id: 1,
    chat_session_id: 1,
    user_id: 1,
    repository_id: null,
    prompt: "Keep making progress",
    completion_condition: null,
    mode_snapshot: {},
    status: "active",
    approval_policy: "manual",
    auto_file_proposals: false,
    auto_submit_jobs: false,
    iteration_count: 0,
    terminal_at: null,
    terminal_reason: null,
    terminal_details: null,
    created_at: "2026-06-27T12:00:00Z",
    updated_at: "2026-06-27T12:00:00Z",
    ...overrides
  }
}

function chatGroup(overrides: Partial<ChatGroupRecord> = {}): ChatGroupRecord {
  return {
    key: "general",
    label: "General",
    repository_id: null,
    chats: [],
    has_more: false,
    ...overrides
  }
}

function chatsIndexPayload(overrides: Partial<ChatsIndexPayload> = {}): ChatsIndexPayload {
  return {
    groups: [],
    repositories: [],
    ...overrides
  }
}

describe("RecentChatsSidebar unread-only navigation", () => {
  const unreadChats = Array.from({ length: 12 }, (_, index) => chatNav({ id: index + 1, title: `Unread ${index + 1}`, unread: true }))

  function renderUnreadOnly(initialPath: string) {
    window.localStorage.setItem(SIDEBAR_SETTINGS_KEY, JSON.stringify({ unread_only: true }))
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input: RequestInfo | URL) => {
      const path = String(input)
      if (path.startsWith("/api/v1/app/chats?"))
        return Promise.resolve(jsonResponse(chatsIndexPayload({ groups: [chatGroup({ chats: unreadChats, has_more: true })] })))
      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={[initialPath]}>
          <div data-testid="scroller" style={{ overflowY: "auto", height: 200 }}>
            <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
          </div>
        </MemoryRouter>
      </QueryClientProvider>
    )
    return { fetchSpy, queryClient }
  }

  const listRequests = (fetchSpy: ReturnType<typeof vi.spyOn>) =>
    fetchSpy.mock.calls.filter(([input]: [RequestInfo | URL, ...unknown[]]) => String(input).startsWith("/api/v1/app/chats?"))

  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("loads an initially open chat with its id in the request", async () => {
    const { fetchSpy } = renderUnreadOnly("/chats/3")

    await screen.findByRole("link", { name: "Unread 3" })
    expect(listRequests(fetchSpy)).toHaveLength(1)
    expect(String(listRequests(fetchSpy)[0][0])).toContain("unread_only=1&active_chat_id=3")
  })

  it("patches rows locally and keeps scroll and pagination when switching chats", async () => {
    const { fetchSpy, queryClient } = renderUnreadOnly("/chats/1")
    await screen.findByRole("link", { name: "Unread 1" })
    const scroller = screen.getByTestId("scroller")
    scroller.scrollTop = 120
    expect(screen.getByRole("button", { name: "Show more" })).toBeInTheDocument()

    // Chat.tsx marks the opened chat read through the shared cache helper.
    act(() => updateChatUnread(queryClient, 1, false))
    expect(screen.getByRole("link", { name: "Unread 1" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("link", { name: "Unread 2" }))
    await waitFor(() => expect(screen.queryByRole("link", { name: "Unread 1" })).not.toBeInTheDocument())
    act(() => updateChatUnread(queryClient, 2, false))

    expect(screen.getByRole("link", { name: "Unread 2" })).toHaveClass("bg-brand/10", "text-brand")
    expect(screen.getByRole("link", { name: "Unread 3" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Show more" })).toBeInTheDocument()
    expect(screen.getByTestId("scroller")).toBe(scroller)
    expect(scroller.scrollTop).toBe(120)
    expect(listRequests(fetchSpy)).toHaveLength(1)
  })
})

describe("RecentChatsSidebar unread-only in-flight mark-read", () => {
  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("removes the previous chat when its read response arrives after navigation", async () => {
    window.localStorage.setItem(SIDEBAR_SETTINGS_KEY, JSON.stringify({ unread_only: true }))
    const chats = [chatNav({ id: 1, title: "First", unread: true }), chatNav({ id: 2, title: "Second", unread: true })]
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(chatsIndexPayload({ groups: [chatGroup({ chats })] })))
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/chats/1"]}>
          <RecentChatsSidebar featureFlags={{}} onCloseDrawer={() => {}} onNotice={() => {}} prefix="" userPresent />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await screen.findByRole("link", { name: "First" })

    // Navigate before chat 1's mark-read response lands (still unread in cache).
    fireEvent.click(screen.getByRole("link", { name: "Second" }))
    expect(screen.getByRole("link", { name: "First" })).toBeInTheDocument()

    act(() => updateChatUnread(queryClient, 1, false))
    await waitFor(() => expect(screen.queryByRole("link", { name: "First" })).not.toBeInTheDocument())
    expect(screen.getByRole("link", { name: "Second" })).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledTimes(1)
  })
})
