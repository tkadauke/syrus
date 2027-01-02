import { useRef } from "react"
import { render } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import type { ExcalidrawImperativeAPI } from "@excalidraw/excalidraw/types"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import { useCanvasSession } from "../workspaceTabs/canvasSession"
import canvas from "./canvas"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

function setup(selected = true) {
  const harness = actionHarness(canvas)
  onTestFinished(harness.dispose)
  let context: ReturnType<typeof useActionContext>
  let elements = [
    { id: "first", version: 1 },
    { id: "second", version: 1 }
  ]
  const state = { name: "Plan", zoom: { value: 1 }, selectedElementIds: (selected ? { first: true } : {}) as Record<string, boolean> }
  const api = {
    getSceneElements: () => elements,
    getAppState: () => state,
    getFiles: () => ({}),
    onChange: () => () => {},
    updateScene: (patch: { elements?: typeof elements; appState?: Partial<typeof state> }) => {
      if (patch.elements) elements = patch.elements
      Object.assign(state, patch.appState)
    }
  }
  function Board() {
    const container = useRef<HTMLDivElement>(null)
    context = useActionContext()
    useCanvasSession("42", api as unknown as ExcalidrawImperativeAPI, container)
    return <div ref={container} />
  }
  const view = render(
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: ["whiteboard"] } }}>
        <Board />
      </ActionScope>
    </MemoryRouter>
  )
  harness.context.publish({ focus: context!.snapshot().focus })
  const snapshots: unknown[] = []
  vi.mocked(postJson).mockImplementation(async (path, body) => {
    if (path.endsWith("/discover")) return { rows: canvas.commands(harness.context.snapshot()).map(({ key }) => ({ key })) }
    if (path.endsWith("/whiteboard_snapshots")) snapshots.push(body)
    return {}
  })
  async function row(id: number) {
    return (await harness.search()).find((r) => r.inventory.includes(id))!
  }
  return { ...harness, api, state, view, row, snapshots }
}

it("covers 291–301 and requires a current selection and confirmation for deletion", async () => {
  const { search, client, state, row, api } = setup()
  expect((await search()).flatMap((r) => r.inventory)).toEqual([291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301])
  const remove = client.prepare(await row(300))!
  expect(remove.confirmation).toBe(true)
  expect(await remove.execute()).toBeUndefined()
  state.selectedElementIds = { second: true }
  expect(await remove.execute(true)).toBeUndefined()
  expect(api.getSceneElements().map((e) => e.id)).toEqual(["first", "second"])
  expect(await search()).toEqual([])
})

it("persists a named scene without transient selection and applies a valid rename", async () => {
  const { client, row, snapshots, state } = setup()
  await client.prepare(await row(291), " Sketch ")!.execute()
  expect(snapshots).toEqual([
    expect.objectContaining({
      name: "Sketch",
      snapshot_kind: "manual",
      scene_json: { elements: expect.any(Array), appState: { name: "Plan", zoom: { value: 1 } }, files: {} }
    })
  ])
  expect((await client.prepare(await row(292), " ")!.execute())?.status).toBe("cancelled")
  await client.prepare(await row(292), "Map")!.execute()
  expect(state.name).toBe("Map")
})

it("backs up the canvas before clearing and leaves it intact on failure or cancellation", async () => {
  const { client, row, snapshots, api } = setup()
  const clear = client.prepare(await row(301))!
  await clear.execute()
  expect(snapshots).toEqual([])
  vi.mocked(postJson).mockRejectedValueOnce(new Error())
  expect((await clear.execute(true))?.status).toBe("cancelled")
  expect(api.getSceneElements()).not.toEqual([])
  await client.prepare(await row(301))!.execute(true)
  expect(snapshots).toMatchObject([{ snapshot_kind: "auto_clear" }])
  expect(api.getSceneElements()).toEqual([])
})

it("retires pending canvas writes on unload and plugin disablement", async () => {
  const { client, row, context, search, view, state } = setup()
  const rename = client.prepare(await row(292), "Changed")!
  view.unmount()
  expect(await rename.execute()).toBeUndefined()
  expect(state.name).toBe("Plan")
  context.update({ ...scope, plugins: [] })
  expect(await search()).toEqual([])
})

it("explains unavailable selection and history actions without disabling canvas navigation", async () => {
  const { search, client } = setup(false)
  const rows = await search()
  for (const id of [293, 297, 298, 299, 300]) {
    const row = rows.find((entry) => entry.inventory.includes(id))!
    expect(row.disabled).toBeTruthy()
    expect(client.prepare(row)).toBeUndefined()
  }
  for (const id of [294, 295, 296]) expect(client.prepare(rows.find((entry) => entry.inventory.includes(id))!)).toBeDefined()
})

it("keeps new edits if the board changes while the recovery snapshot is being saved", async () => {
  const { client, row, api } = setup()
  const clear = client.prepare(await row(301))!
  vi.mocked(postJson).mockImplementationOnce(async () => {
    api.getSceneElements().push({ id: "later", version: 1 })
    return {}
  })
  await clear.execute(true)
  expect(api.getSceneElements().map((e) => e.id)).toEqual(["first", "second", "later"])
})
