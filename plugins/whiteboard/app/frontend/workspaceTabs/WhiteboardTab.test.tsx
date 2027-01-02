import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import type { ChatPayload, ChatWhiteboardElement } from "@app/api/chats"
import { afterEach, describe, expect, it, vi } from "vitest"
import WhiteboardTab from "./WhiteboardTab"

// Excalidraw takes initialData only at mount. A live scene must reach its
// imperative API before a subsequent edit can persist the new elements.
vi.mock("@excalidraw/excalidraw", async () => {
  const { useState, useLayoutEffect } = await import("react")
  type Scene = { elements: ChatWhiteboardElement[]; appState: Record<string, unknown> }
  return {
    Excalidraw({
      excalidrawAPI,
      initialData,
      onChange
    }: {
      excalidrawAPI: (api: { updateScene: (scene: Scene) => void; addFiles: () => void }) => void
      initialData: Scene
      onChange: (elements: ChatWhiteboardElement[], appState: unknown, files: unknown) => void
    }) {
      const [scene, setScene] = useState(initialData)
      useLayoutEffect(() => {
        excalidrawAPI({ updateScene: setScene, addFiles: () => {} })
      }, [])
      const edit = (resize: boolean) => {
        if (!resize) return onChange(scene.elements, { ...scene.appState, viewBackgroundColor: "#abc" }, {})
        const elements = scene.elements.map((element) =>
          element.type === "arrow"
            ? {
                ...element,
                x: 140,
                width: 260,
                points: [
                  [0, 0],
                  [260, 0]
                ],
                version: 2
              }
            : { ...element, x: 240, version: 2 }
        )
        onChange(elements, scene.appState, {})
      }
      return (
        <>
          <button onClick={() => edit(false)}>Change background</button>
          <button onClick={() => edit(true)}>Resize arrow</button>
        </>
      )
    }
  }
})

const arrow = {
  id: "arrow-1",
  type: "arrow",
  x: 100,
  y: 50,
  width: 200,
  height: 0,
  points: [
    [0, 0],
    [200, 0]
  ],
  startBinding: { elementId: "box-1", focus: 0, gap: 1 },
  endBinding: { elementId: "box-2", focus: 0, gap: 1 },
  boundElements: [{ id: "label-1", type: "text" }]
}
const label = {
  id: "label-1",
  type: "text",
  text: "flows",
  originalText: "flows",
  containerId: "arrow-1",
  x: 170,
  y: 38,
  width: 60,
  height: 25
}

function payload(version: number, elements: ChatWhiteboardElement[]): ChatPayload {
  return {
    chat: { id: 8 },
    whiteboard: { version, elements, appState: {}, files: {}, loaded: true },
    paths: { app_whiteboard_path: "/api/v1/app/chats/8/whiteboard" }
  } as unknown as ChatPayload
}

function renderTab(chatPayload: ChatPayload) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <WhiteboardTab payload={chatPayload} />
    </QueryClientProvider>
  )
}

describe("WhiteboardTab bound arrow labels", () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  async function editAndReadSave(name: string) {
    const saves: unknown[] = []
    vi.stubGlobal("fetch", async (path: string, options?: RequestInit) => {
      if (path === "/api/v1/app/chats/8/whiteboard" && options?.method === "PATCH") saves.push(JSON.parse(String(options.body)))
      return Response.json({ version: 3 })
    })
    fireEvent.click(await screen.findByRole("button", { name }))
    await waitFor(() => expect(saves, "Expected a whiteboard PATCH after the edit").not.toHaveLength(0))
    return saves[0]
  }

  it("supplies the bound arrow and visible text together on initial load", async () => {
    renderTab(payload(1, [arrow, label]))

    expect(await screen.findByText("2 canvas elements")).toBeVisible()
    expect(await editAndReadSave("Change background")).toMatchObject({
      elements: [arrow, label],
      expected_version: 1
    })
  })

  it("keeps the arrow and label associated after a live update", async () => {
    const view = renderTab(payload(1, []))
    await screen.findByRole("button", { name: "Resize arrow" })

    view.rerender(
      <QueryClientProvider client={new QueryClient()}>
        <WhiteboardTab payload={payload(2, [arrow, label])} />
      </QueryClientProvider>
    )

    expect(await screen.findByText("2 canvas elements")).toBeVisible()
    expect(await editAndReadSave("Change background")).toMatchObject({
      elements: [arrow, label],
      appState: { viewBackgroundColor: "#abc" },
      expected_version: 2
    })
  })

  it("persists resized bound geometry without losing the arrow label association", async () => {
    renderTab(payload(1, [arrow, label]))

    expect(await editAndReadSave("Resize arrow")).toMatchObject({
      elements: [
        {
          ...arrow,
          x: 140,
          width: 260,
          points: [
            [0, 0],
            [260, 0]
          ],
          version: 2
        },
        { ...label, x: 240, version: 2 }
      ],
      appState: {},
      files: {},
      expected_version: 1
    })
  })
})
