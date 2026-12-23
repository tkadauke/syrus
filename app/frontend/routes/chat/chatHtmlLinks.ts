import type { ChatPreviewPanel } from "../../api/chats"

// What a chat link resolves to when it points at an HTML file the shared
// preview engine can render, instead of at raw bytes on the Syrus origin.
export type ChatHtmlLink =
  | { kind: "repository"; path: string }
  | { kind: "panel"; panelId: number; versionId: number | null; path: string }

const HTML_PATH = /\.html?$/i

export function isHtmlPath(path: string) {
  return HTML_PATH.test(path)
}

// Drops a `?query` or `#fragment` so `…/index.html#top` is still recognised as
// the file. Only used to classify; the preview itself opens the bare path.
export function stripHrefSuffix(href: string) {
  return href.replace(/[?#].*$/, "")
}

// A path is acceptable only if it is plainly relative and inside the root. The
// server jails it again; this keeps traversal and odd separators from ever
// reaching a request.
export function isSafeRelativeHtmlPath(path: string) {
  if (!path || path.startsWith("/") || path.includes("\0") || path.includes("\\")) return false
  if (path.split("/").some((segment) => segment === ".." || segment === "." || segment === "")) return false
  return isHtmlPath(path)
}

// `link` is what resolveWorkspaceFileLink returned for the (suffix-stripped)
// href: a path already known to live inside the attached repository's chat
// workspace on this Syrus origin.
export function repositoryHtmlLink(link: { path: string } | null): ChatHtmlLink | null {
  if (!link || !isSafeRelativeHtmlPath(link.path)) return null
  return { kind: "repository", path: link.path }
}

const CHAT_PANEL_FILE = /^\/api\/v1\/app\/chats\/(\d+)\/preview_panels\/(\d+)\/files\/(.+)$/
const PANEL_FILE = /^\/api\/v1\/app\/preview_panels\/(\d+)\/files\/(.+)$/

// An explicitly attached preview-panel version: a same-origin link to one of
// this chat's own panels' HTML files, optionally pinned with ?v= (the
// same spelling the panel file endpoints use; ?version_id= is accepted too).
export function panelHtmlLink(
  href: string,
  chatId: number,
  panels: Pick<ChatPreviewPanel, "id">[] | undefined,
  origin: string = window.location.origin
): ChatHtmlLink | null {
  let url: URL
  try {
    url = new URL(href, origin)
  } catch (_error) {
    // handled-error-expected: an unparsable href is simply not a preview link.
    return null
  }
  if (url.origin !== origin) return null

  let panelId: number
  let rawPath: string
  const scoped = url.pathname.match(CHAT_PANEL_FILE)
  if (scoped) {
    if (Number(scoped[1]) !== chatId) return null
    panelId = Number(scoped[2])
    rawPath = scoped[3]
  } else {
    const bare = url.pathname.match(PANEL_FILE)
    if (!bare) return null
    panelId = Number(bare[1])
    rawPath = bare[2]
  }

  if (!panels?.some((panel) => panel.id === panelId)) return null

  let path: string
  try {
    path = decodeURIComponent(rawPath)
  } catch (_error) {
    // handled-error-expected: malformed percent-encoding is not a valid preview path.
    return null
  }
  if (!isSafeRelativeHtmlPath(path)) return null

  const rawVersion = url.searchParams.get("v") ?? url.searchParams.get("version_id")
  const versionId = rawVersion && /^\d+$/.test(rawVersion) ? Number(rawVersion) : null
  return { kind: "panel", panelId, versionId, path }
}
