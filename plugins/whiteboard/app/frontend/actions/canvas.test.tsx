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

type ElementFixture = { id: string; version: number; type?: string; frameId?: string; containerId?: string; isDeleted?: boolean }
function setup(selected = true, initial?: ElementFixture[]) {
  const harness = actionHarness(canvas)
  onTestFinished(harness.dispose)
  let context: ReturnType<typeof useActionContext>
  let elements: ElementFixture[] = initial ?? [
    { id: "first", version: 1 },
    { id: "second", version: 1 }
  ]
  const state = { name: "Plan", zoom: { value: 1 }, selectedElementIds: (selected ? { first: true } : {}) as Record<string, boolean> }
  const api = {
    getSceneElements: () => elements.filter((e) => !e.isDeleted),
    getName: () => state.name,
    getSceneElementsIncludingDeleted: () => elements,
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
    if (path.endsWith("/lookup"))
      return { rows: ["SVG", "PNG"].map((id) => ({ id, label: id, type: "format", revision: harness.context.snapshot().focus!.revision })) }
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

it("explains unavailable selection and history actions and ignores zoom limits outside the active canvas", async () => {
  render(<button className="zoom-in-button" disabled />)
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
    api.getSceneElementsIncludingDeleted().push({ id: "later", version: 1 })
    return {}
  })
  await clear.execute(true)
  expect(api.getSceneElements().map((e) => e.id)).toEqual(["first", "second", "later"])
})

const labeled = [
  { id: "first", type: "rectangle", version: 1 },
  { id: "label", type: "text", containerId: "first", version: 1 }
]
const frame = [
  { id: "first", type: "frame", version: 1 },
  { id: "child", type: "rectangle", frameId: "first", version: 1 },
  { id: "caption", type: "text", containerId: "child", frameId: "first", version: 1 }
]

vi.mock("@excalidraw/excalidraw", () => ({
  exportToBlob: async ({ elements }: { elements: ElementFixture[] }) => new Blob([JSON.stringify(elements.map((e) => e.id))]),
  exportToSvg: async ({ elements }: { elements: ElementFixture[] }) => ({ outerHTML: JSON.stringify(elements.map((e) => e.id)) })
}))

it.each([
  { format: "PNG", shape: labeled },
  { format: "SVG", shape: frame }
])("exports all selected content to $format and excludes unrelated elements", async ({ format, shape }) => {
  const { client, row, signal } = setup(true, [...shape, { id: "outside", version: 1 }])
  const action = await row(293)
  const choice = (await client.lookup(action, "", signal)).find((c) => c.id === format)!
  let data!: Blob
  const create = vi.spyOn(URL, "createObjectURL").mockImplementation((blob) => {
    data = blob as Blob
    return "blob:selection"
  })
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  onTestFinished(() => {
    create.mockRestore()
    click.mockRestore()
  })
  expect((await client.prepare(action, undefined, choice)!.execute())?.status).toBe("completed")
  expect(JSON.parse(await data.text())).toEqual(shape.map((e) => e.id))
})

it.each([labeled, frame].map((shape) => ({ shape })))(
  "counts bound records, frame children and deleted records at the persisted duplicate limit",
  async ({ shape }) => {
    const scene = Array.from({ length: 1000 - shape.length * 2 }, (_, i) => ({ id: String(i), version: 1, isDeleted: i === 0 }))
    const exact = setup(true, [...shape, ...scene])
    expect((await exact.row(299)).disabled).toBeUndefined()
    exact.view.unmount()
    exact.dispose()
    const over = setup(true, [...shape, ...scene, { id: "last", version: 1 }])
    expect((await over.row(299)).disabled).toBeTruthy()
  }
)
