// The epic marker is machine metadata embedded in descriptions and issue
// bodies. Keep it available in forms and API payloads, but never show it to
// readers when the surrounding prose is rendered.
const EPIC_MARKER_PATTERN = /<!--\s*syrus-epic\b[\s\S]*?-->[ \t]*(?:\r?\n)?/gi

export function stripEpicMarker(text: string | null | undefined): string | null {
  if (!text) return text ?? null
  const stripped = text.replace(EPIC_MARKER_PATTERN, "").trim()
  return stripped.length > 0 ? stripped : null
}
