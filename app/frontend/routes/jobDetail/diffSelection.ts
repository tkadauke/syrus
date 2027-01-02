// Read only code cells inside the file that received the gesture. Line
// numbers, annotations, intervening comments and the other side of a split
// diff must never become part of the discussion.
const cellSelector = "[data-diff-code],[data-diff-split-side]"
function cellFor(node: Node) {
  return (node instanceof Element ? node : node.parentElement)?.closest<HTMLElement>(cellSelector)
}

export function selectedDiffLines(root: HTMLElement) {
  const selection = window.getSelection()
  if (selection?.rangeCount !== 1 || selection.isCollapsed) return null
  const range = selection.getRangeAt(0)
  const start = cellFor(range.startContainer)
  const end = cellFor(range.endContainer)
  const path = root.dataset.diffFile
  if (!path || !start || !end || !root.contains(start) || !root.contains(end)) return null
  const side = start.dataset.diffSplitSide ?? start.dataset.diffCode
  if (!side || side !== (end.dataset.diffSplitSide ?? end.dataset.diffCode)) return null
  const cells = Array.from(root.querySelectorAll<HTMLElement>(cellSelector))
  const lines: string[] = []
  let first = 0
  for (const cell of cells.slice(cells.indexOf(start), cells.indexOf(end) + 1)) {
    if ((cell.dataset.diffSplitSide ?? cell.dataset.diffCode) !== side) {
      if (!cell.dataset.diffSplitSide) return null
      continue
    }
    const anchor = cell.closest<HTMLElement>("[data-diff-anchor]")?.dataset.diffAnchor
    const number = Number(anchor?.split(":")[side === "old" ? 1 : 2])
    if (!number || (first && number !== first + lines.length)) return null
    first ||= number
    lines.push(cell.textContent ?? "")
  }
  if (!lines.length) return null
  return { path, side, first, last: first + lines.length - 1, text: lines.join("\n") }
}
