// The epic marker (`<!-- syrus-epic: ... -->`) is machine metadata that some
// renderers show as literal text; it is meaningless to a reader of the issue.
const EPIC_MARKER_PATTERN = /<!--\s*syrus-epic\b[\s\S]*?-->[ \t]*(?:\r?\n)?/gi

export function stripEpicMarker(text: string | null | undefined): string | null {
  if (!text) return text ?? null
  const stripped = text.replace(EPIC_MARKER_PATTERN, "").trim()
  return stripped.length > 0 ? stripped : null
}
