import { act, render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it } from "vitest"
import type { ChatPayload, ChatRenderItem } from "./api/chats"
import { createInstance, type BackendModule } from "i18next"
import { I18nextProvider } from "react-i18next"
import i18n from "./i18n"
import { renderPluginChatMessage, type PluginChatMessageProps } from "./pluginChatMessageRenderers"
import { preloadPluginContributions, registerPluginContribution, registerPluginContributionPreloader } from "./pluginContributionRegistry"
import { ChatMessage } from "./routes/chat/MessageCards"

// Keep the shared, preloaded translations intact while this page waits for its plugin.
async function pendingTranslations() {
  let release!: () => void
  const pending = new Promise<void>((resolve) => {
    release = resolve
  })
  const backend: BackendModule = {
    type: "backend",
    init: () => {},
    read(language, namespace, callback) {
      void pending.then(() => callback(null, i18n.getResourceBundle(language, namespace) ?? {}))
    }
  }
  const instance = createInstance()
  await instance.use(backend).init({ lng: "en", fallbackLng: false, ns: [], react: { useSuspense: true } })
  return { instance, release }
}

function props(): PluginChatMessageProps {
  return {
    item: { id: 1, role: "assistant", text: "Hello from Maya", created_at: new Date().toISOString() } as PluginChatMessageProps["item"],
    payload: { messages: [], pending_actions: [], pending_action_groups: [] } as unknown as PluginChatMessageProps["payload"],
    presentation: { component: "coworkers/CoworkerMessage", data: { handle: "maya", direction: "incoming" } },
    prefix: "",
    queryKey: ["chats", 1] as unknown as PluginChatMessageProps["queryKey"],
    readOnly: true,
    entranceClass: "",
    onNotice: () => {}
  }
}

describe("renderPluginChatMessage", () => {
  // Regression: a coworker message rendered before the coworkers namespace was
  // loaded suspended inside a synchronous update, and React threw #426
  // ("A component suspended while responding to synchronous input"), taking
  // the whole chat page down.
  it("renders a plugin message without suspending while its translations load", async () => {
    const { instance, release } = await pendingTranslations()
    const client = new QueryClient()

    // No Suspense boundary: a suspending renderer would leave nothing on screen.
    act(() => {
      render(
        <QueryClientProvider client={client}>
          <I18nextProvider i18n={instance}>
            <MemoryRouter>{renderPluginChatMessage(props())}</MemoryRouter>
          </I18nextProvider>
        </QueryClientProvider>
      )
    })

    expect(screen.getByText("Hello from Maya")).toBeInTheDocument()
    expect(screen.getByRole("article", { busy: true })).toHaveTextContent("Hello from Maya")
    await act(async () => release())
    expect(await screen.findByText("@maya")).toBeInTheDocument()
    expect(screen.queryByRole("article", { busy: true })).not.toBeInTheDocument()
    expect(screen.getByText("Hello from Maya")).toBeInTheDocument()
  })
})

function renderPluginMessage() {
  const item = {
    type: "message",
    id: 91,
    role: "assistant",
    text: "Existing fallback",
    attachments: [],
    bookmarkable: false,
    plugin_message: { component: "late_renderer_test/Message" }
  } as Extract<ChatRenderItem, { type: "message" }>
  const payload = { chat: { id: 122 } } as ChatPayload
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })

  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <ChatMessage item={item} payload={payload} prefix="" queryKey={["chats", "122", ""] as const} onNotice={() => {}} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("plugin chat message renderers", () => {
  it("shows the existing fallback before preload finishes and updates after registration", async () => {
    let release!: () => void
    const loading = new Promise<void>((resolve) => {
      release = resolve
    })
    registerPluginContributionPreloader("late_renderer_test", async () => {
      await loading
      registerPluginContribution("chat_message_renderer", "late_renderer_test", "Message", {
        default: () => <span>Late plugin message</span>
      })
    })

    const preload = preloadPluginContributions(["late_renderer_test"])
    const { container } = renderPluginMessage()
    expect(container).toBeEmptyDOMElement()

    await act(async () => {
      release()
      await preload
    })

    expect(screen.getByText("Late plugin message")).toBeInTheDocument()
  })
})
