import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { type GraphEdge, type GraphNode, TopoDepGraph, computeNodeLayers, computeOrderedColumns } from "./TopoDepGraph"

function CurrentPath() {
  return <output aria-label="Current path">{useLocation().pathname}</output>
}

type NodeOverrides = Partial<Extract<GraphNode, { kind: "epic" }>> | (Partial<Extract<GraphNode, { kind: "job" }>> & { kind: "job" })

function node(id: string, overrides: NodeOverrides = {}): GraphNode {
  const defaults = {
    id,
    label: `${id} Test label`,
    state: "open",
    epic_id: 1,
    url: `/epics/${id}`,
    is_focal: false
  }
  return overrides.kind === "job" ? { ...defaults, ...overrides } : { ...defaults, kind: "epic", ...overrides }
}

function edge(from_id: string, to_id: string): GraphEdge {
  return { from_id, to_id }
}

function renderGraph(nodes: GraphNode[], edges: GraphEdge[]) {
  render(
    <MemoryRouter>
      <TopoDepGraph edges={edges} nodes={nodes} />
      <CurrentPath />
    </MemoryRouter>
  )
}

// --- Layer assignment logic ---

describe("computeNodeLayers", () => {
  it("assigns layer 0 to all nodes when there are no edges", () => {
    const nodes = [node("a"), node("b"), node("c")]
    const layers = computeNodeLayers(nodes, [])
    expect(layers.get("a")).toBe(0)
    expect(layers.get("b")).toBe(0)
    expect(layers.get("c")).toBe(0)
  })

  it("assigns layer 1 to a direct successor", () => {
    const nodes = [node("a"), node("b")]
    const layers = computeNodeLayers(nodes, [edge("a", "b")])
    expect(layers.get("a")).toBe(0)
    expect(layers.get("b")).toBe(1)
  })

  it("assigns increasing layers along a chain", () => {
    const nodes = [node("a"), node("b"), node("c")]
    const layers = computeNodeLayers(nodes, [edge("a", "b"), edge("b", "c")])
    expect(layers.get("a")).toBe(0)
    expect(layers.get("b")).toBe(1)
    expect(layers.get("c")).toBe(2)
  })

  it("assigns the maximum predecessor layer plus one for a diamond shape", () => {
    // a → b
    // a → c
    // b → d   (d should land at layer 2, not 1)
    // c → d
    const nodes = [node("a"), node("b"), node("c"), node("d")]
    const edges = [edge("a", "b"), edge("a", "c"), edge("b", "d"), edge("c", "d")]
    const layers = computeNodeLayers(nodes, edges)
    expect(layers.get("a")).toBe(0)
    expect(layers.get("b")).toBe(1)
    expect(layers.get("c")).toBe(1)
    expect(layers.get("d")).toBe(2)
  })

  it("handles nodes not referenced by any edge", () => {
    const nodes = [node("a"), node("b"), node("isolated")]
    const layers = computeNodeLayers(nodes, [edge("a", "b")])
    expect(layers.get("isolated")).toBe(0)
  })

  it("ignores edges that reference unknown node IDs", () => {
    const nodes = [node("a")]
    const layers = computeNodeLayers(nodes, [edge("a", "ghost")])
    expect(layers.get("a")).toBe(0)
  })

  it("returns an empty map for an empty node list", () => {
    const layers = computeNodeLayers([], [])
    expect(layers.size).toBe(0)
  })

  it("assigns deeper layers to a long chain", () => {
    const nodes = [node("a"), node("b"), node("c"), node("d"), node("e")]
    const edges = [edge("a", "b"), edge("b", "c"), edge("c", "d"), edge("d", "e")]
    const layers = computeNodeLayers(nodes, edges)
    expect(layers.get("e")).toBe(4)
  })
})

// --- Crossing-reduction layout ---

function columnIds(columns: GraphNode[][]): string[][] {
  return columns.map((col) => col.map((n) => n.id))
}

describe("computeOrderedColumns", () => {
  it("keeps layer assignment behavior identical to computeNodeLayers", () => {
    const nodes = [node("a"), node("b"), node("c"), node("d")]
    const edges = [edge("a", "b"), edge("a", "c"), edge("b", "d"), edge("c", "d")]
    const columns = computeOrderedColumns(nodes, edges)
    const layers = computeNodeLayers(nodes, edges)

    expect(columns).toHaveLength(3)
    for (const [layerIdx, col] of columns.entries()) {
      for (const n of col) expect(layers.get(n.id)).toBe(layerIdx)
    }
  })

  it("reorders a crossing-prone two-layer graph to remove the crossing", () => {
    // a -> d and b -> c cross when b/c/d keep raw input order.
    const nodes = [node("a"), node("b"), node("c"), node("d")]
    const edges = [edge("a", "d"), edge("b", "c")]

    const columns = computeOrderedColumns(nodes, edges)

    expect(columnIds(columns)).toEqual([
      ["a", "b"],
      ["d", "c"]
    ])
  })

  it("routes a multi-layer edge through dummy layers without distorting unrelated card order", () => {
    // p -> m1 and p -> m2 put m1/m2 in layer 1; m1 -> q and m2 -> s put q/s in
    // layer 2. p -> q skips layer 1 entirely and needs a dummy lane there.
    const nodes = [node("p"), node("m1"), node("m2"), node("q"), node("s")]
    const edges = [edge("p", "m1"), edge("p", "m2"), edge("m1", "q"), edge("m2", "s"), edge("p", "q")]

    const columns = computeOrderedColumns(nodes, edges)

    expect(columnIds(columns)).toEqual([["p"], ["m1", "m2"], ["q", "s"]])
    // The dummy lane for p -> q is internal to layout only.
    expect(columns.flat().map((n) => n.id)).toHaveLength(nodes.length)
    expect(columns.flat().some((n) => n.id.includes("dummy"))).toBe(false)
  })

  it("produces a deterministic order when multiple layout nodes tie on barycenter score", () => {
    // p -> z forces z into layer 1; z -> t1 / z -> t2 force t1/t2 into layer
    // 2. p -> t1 and p -> t2 each skip layer 1 and add a dummy lane there —
    // both dummies connect only to p, so they tie on barycenter score with
    // each other (and with z) on the very first sweep.
    const nodes = [node("p"), node("z"), node("t1"), node("t2")]
    const edges = [edge("p", "z"), edge("z", "t1"), edge("z", "t2"), edge("p", "t1"), edge("p", "t2")]

    const first = computeOrderedColumns(nodes, edges)
    const second = computeOrderedColumns(
      nodes.map((n) => ({ ...n })),
      edges.map((e) => ({ ...e }))
    )

    expect(columnIds(first)).toEqual(columnIds(second))
    expect(columnIds(first)).toEqual([["p"], ["z"], ["t1", "t2"]])
  })

  it("returns an empty array for an empty node list", () => {
    expect(computeOrderedColumns([], [])).toEqual([])
  })
})

// --- Render ---

describe("TopoDepGraph", () => {
  beforeEach(() => {
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })

  it("renders nothing when there are no nodes", () => {
    const { container } = render(
      <MemoryRouter>
        <TopoDepGraph edges={[]} nodes={[]} />
      </MemoryRouter>
    )
    expect(container.firstChild).toBeNull()
  })

  it("renders a button for each node showing its label", () => {
    renderGraph([node("epic_1", { label: "EPIC-1 My Epic" }), node("epic_2", { label: "EPIC-2 Other Epic" })], [])
    expect(screen.getByText("My Epic")).toBeInTheDocument()
    expect(screen.getByText("Other Epic")).toBeInTheDocument()
  })

  it("renders the slug portion of the label in monospace", () => {
    renderGraph([node("n", { label: "EPIC-7 Big feature" })], [])
    expect(screen.getByText("EPIC-7")).toBeInTheDocument()
    expect(screen.getByText("Big feature")).toBeInTheDocument()
  })

  it("renders the state pill for each node", () => {
    renderGraph(
      [
        node("epic_1", { state: "in_progress", work_status: { state: "in_progress", effective_state: "landing", outcome: null } }),
        node("job_2", { kind: "job", state: "closed", work_status: { state: "closed", effective_state: "merged", outcome: "merged" } }),
        node("job_3", { kind: "job", state: "closed" }),
        node("job_4", { kind: "job", state: "queued" }),
        node("job_5", { kind: "job", state: "running" }),
        node("job_6", { kind: "job", state: "failed" })
      ],
      []
    )
    for (const [label, tone] of [
      ["Landing", "info"],
      ["Merged", "success"],
      ["Closed", "neutral"],
      ["Queued", "info"],
      ["Running", "info"],
      ["Failed", "danger"]
    ]) {
      expect(screen.getByText(label).closest("[data-work-tone]")).toHaveAttribute("data-work-tone", tone)
    }
    expect(document.querySelectorAll("[data-work-motion=spin]")).toHaveLength(1)
    expect(document.querySelectorAll("[data-work-motion=dock]")).toHaveLength(1)
    expect(document.querySelector("[data-work-motion=fade]")).toBeNull()
  })

  it("applies focal ring styling to the focal node", () => {
    renderGraph([node("f", { is_focal: true })], [])
    expect(screen.getByTestId("epic-compact-card").className).toContain("ring-2")
  })

  it("does not apply ring styling to non-focal nodes", () => {
    renderGraph([node("n", { is_focal: false })], [])
    expect(screen.getByTestId("epic-compact-card").className).not.toContain("ring-2")
  })

  it("applies a gray left accent to epicless job nodes", () => {
    renderGraph([node("j", { kind: "job", epic_id: null })], [])
    expect(screen.getByTestId("job-compact-card").className).toContain("border-l-4")
  })

  it("does not apply a left accent to job nodes that belong to an epic", () => {
    renderGraph([node("j", { kind: "job", epic_id: 5 })], [])
    expect(screen.getByTestId("job-compact-card").className).not.toContain("border-l-4")
  })

  it("does not apply a left accent to epic nodes", () => {
    renderGraph([node("e", { kind: "epic", epic_id: null })], [])
    expect(screen.getByTestId("epic-compact-card").className).not.toContain("border-l-4")
  })

  it("navigates to the node url when clicked", () => {
    renderGraph([node("n", { url: "/epics/EPIC-7" })], [])
    fireEvent.click(screen.getByRole("link", { name: "n Test label" }))
    expect(screen.getByRole("status", { name: "Current path" })).toHaveTextContent("/epics/EPIC-7")
  })

  it("navigates to job url for job nodes", () => {
    renderGraph([node("j", { kind: "job", url: "/jobs/JOB-42" })], [])
    fireEvent.click(screen.getByRole("link", { name: "j Test label" }))
    expect(screen.getByRole("status", { name: "Current path" })).toHaveTextContent("/jobs/JOB-42")
  })

  it("renders all nodes as compact cards", () => {
    const nodes = [node("a"), node("b"), node("c")]
    renderGraph(nodes, [])
    for (const { label } of nodes) expect(screen.getByRole("link", { name: label })).toHaveAttribute("data-testid", "epic-compact-card")
  })

  it("renders graph slugs as copyable controls without navigating the card", () => {
    renderGraph([node("epic_7", { label: "EPIC-7 Big feature", url: "/epics/7" })], [])

    fireEvent.click(screen.getByRole("button", { name: "Copy EPIC-7 to clipboard" }))

    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("EPIC-7")
    expect(screen.getByRole("status", { name: "Current path" })).toHaveTextContent(/^\/$/)
  })

  it("removes old arrows immediately when the graph changes", () => {
    const { container, rerender } = render(
      <MemoryRouter>
        <TopoDepGraph edges={[edge("a", "b")]} nodes={[node("a"), node("b")]} />
      </MemoryRouter>
    )

    expect(container.querySelectorAll("path[marker-end]")).toHaveLength(1)

    rerender(
      <MemoryRouter>
        <TopoDepGraph edges={[]} nodes={[node("a")]} />
      </MemoryRouter>
    )

    expect(container.querySelectorAll("path[marker-end]")).toHaveLength(0)
  })

  it("places nodes with edges in separate columns", () => {
    renderGraph([node("a"), node("b")], [edge("a", "b")])
    const first = screen.getByRole("link", { name: "a Test label" })
    const second = screen.getByRole("link", { name: "b Test label" })
    expect(first.parentElement).not.toBe(second.parentElement)
  })

  it("accepts a className prop applied to the container", () => {
    const { container } = render(
      <MemoryRouter>
        <TopoDepGraph className="my-custom" edges={[]} nodes={[node("n")]} />
      </MemoryRouter>
    )
    expect(container.firstChild).toHaveClass("my-custom")
  })

  it("sizes the graph to its content so overflow parents can scroll it", () => {
    const { container } = render(
      <MemoryRouter>
        <TopoDepGraph edges={[edge("a", "b")]} nodes={[node("a"), node("b")]} />
      </MemoryRouter>
    )

    expect(container.firstChild).toHaveClass("min-w-full")
    expect(container.firstChild).toHaveClass("w-max")
  })

  it("renders a label with no title portion without an extra paragraph", () => {
    renderGraph([node("n", { label: "SOLO" })], [])
    expect(screen.getByText("SOLO")).toBeInTheDocument()
    // No trailing paragraph for the empty title
    expect(screen.queryByRole("paragraph")).not.toBeInTheDocument()
  })
})
