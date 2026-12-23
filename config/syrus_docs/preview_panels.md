# Preview Panels

Preview panels let planning-mode chat agents build and show live HTML/CSS/JS
mockups, Markdown notes, PDFs, SVGs, and raster images in the chat sidebar.
They serve static files rather than a running application. A chat may have
several independently closeable panels.

Panels are private by default, which means they are visible to people who can
open the chat. An operator may explicitly make a panel public and copy its URL.
Public panels are visible to anyone with that URL.

## Execution modes

HTML previews always run on their own isolated origin, never on the Syrus
application origin, and never receive Syrus credentials. Each preview runs in
one of two modes, chosen from a control in the panel toolbar that sits outside
the previewed page:

- **Interactive** (the default for mockups): JavaScript runs. Network
  connections, form submission, top-level navigation, popups, downloads, nested
  frames, and device APIs (camera, microphone, location, clipboard, and similar)
  start denied; supported ones can be requested on demand (see below). Scripts load only from the published version itself; remote
  script URLs are blocked.
- **Static**: scripts and every other active capability are disabled; the page
  is inert.

### Asking for permission (interactive previews)

An interactive preview can ask for narrow authority when it needs it. The
question is always shown by Syrus, above the preview and outside the previewed
page; the page cannot see, move, or answer it. You can choose **Allow once**,
**Allow for this preview session**, **Always allow for this repository** (for
you only, for exactly that capability and scope), or **Deny**.

What a page can ask for:

- **Network requests** (`fetch`, `XMLHttpRequest`, `sendBeacon`) and **form
  submissions**, per HTTP method and destination origin. Syrus makes the
  request from its server without your Syrus login, cookies, or browser
  credentials, and returns the response to the page. Only `http` and `https`
  to public addresses work: Syrus itself, preview origins, localhost, private
  and link-local networks, and cloud metadata addresses are always refused, as
  are redirects into them, responses over 5 MB, and responses' cookies and
  security headers.
- **Opening an external link** or `window.open` in a new tab.
- **Downloads** of generated files, and **clipboard** read or write.
- **Camera, microphone, and location.** These apply to the whole page, so they
  are session or always only, and the preview reloads once to apply them.
- **External images, styles, fonts, and media** are blocked at first. Syrus
  shows a notice naming the blocked origin; allowing it (session or always)
  reloads the preview with only that origin permitted.

Static previews never ask and never get any of this. Top-level Syrus
navigation, local files and the checkout, unrestricted popups, and service
workers are never available. WebSockets, EventSource, and WebRTC stay blocked,
and a page that navigates its own frame to an external site (`location.href`,
`assign`, `replace`, or a meta refresh) is turned into the same approval-gated
open-link request instead of loading directly; the embedding Syrus page's
`frame-src` allowlist additionally refuses any frame load outside the preview
base domain. Because that allowlist is a wildcard, interactive mode is only
offered in browsers that expose the Navigation API (so every self-navigation is
brokered); other browsers keep the preview static. Revoke an always-grant with
`DELETE /api/v1/app/preview_capabilities/grants/<id>`.

Every panel session, private or public, gets a disposable origin per signed
session token (`preview-panel-<id>-<session id>`): a token works only on the
origin it was issued for, and the origin stops serving when the token expires.
The token is also bound to one immutable version and one execution mode, so
relative assets always come from that version and the page cannot escalate by
navigating itself to another `v` or `mode`; conflicting parameters are
refused. Selecting another version or mode from the toolbar mints a new
origin. For public panels the token only pins the session and is not an access
credential; the bare public URL always serves the current version in the
default mode and refuses `v` or `mode` parameters.

Relative assets resolve only from the exact published version being shown.
Paths that try to leave the version, such as `../` in any encoding, are
rejected. Switching versions or modes reloads the preview with the matching
policy.

The bundled `mockups` plugin provides these planning-mode tools:

- `show_preview(panel_id?, title, entry_file: "index.html")` creates an empty
  panel when no id is supplied. Write its files, then call `show_preview` with
  that id to publish a version. Repeated calls publish new versions without
  overwriting earlier ones.
- `write_preview_file(panel_id, path, content)` creates or replaces a scratch
  file for the panel.
- `edit_preview_file(panel_id, path, old_string, new_string, replace_all:)`
  edits a scratch file; `old_string` must be unique unless `replace_all` is set.
- `render_preview(panel_id, viewport: "desktop"|"tablet"|"mobile", width?, height?,
  full_page?, wait_ms?, entry_file?)` renders the panel's current unpublished
  scratch files and returns a PNG screenshot the agent can inspect, without
  creating a version, changing the current version, or notifying anyone. It
  requires the Browser plugin and only reaches the panel's own scratch files.
  Agents are instructed to open, write, render desktop and mobile states, fix
  defects, then publish with `show_preview`; this is guidance, not a gate.
- `close_preview(panel_id)` closes the transient chat tab. A published mockup
  remains reachable through the returned `mockup_slug`.

Both file tools are jailed to the selected panel's scratch directory. Preview
panel tools are available only in planning-mode chats; Coding Mode and Local
Mode use their writable checkout tools instead.

`show_preview` returns a `version_id`. Pass
`preview_panel_version:<version_id>` in `propose_job`'s `media` array to attach
that exact version to an implementation Job. The implementing agent receives
the source files as reference material.

Panel payloads include only the current version summary by default. The
standalone panel endpoint accepts `?include=versions` when the version picker
needs the complete history. Export archives are cached by immutable version id,
so repeated downloads do not rebuild the same zip in memory.

## Checked-in HTML files

The chat's **Files** workspace can preview `.html`/`.htm` files from an attached
repository with the same engine. Files always open as raw source first;
**Preview** is an explicit choice. The preview shows the selected commit (or the
live checkout), serves relative assets only from the HTML file's own directory (for a repository-root page, only the files the page itself references)
(no symlinks, hidden, ignored, dependency or credential-looking files; at most
200 files and 8 MB), and shows an always-visible **Static** or **Interactive**
badge outside the frame. Static never asks for permissions. Interactive uses the
permission prompts above. Choosing another file or commit closes the preview and
returns to Raw; **Reload** re-snapshots the live checkout. On narrow screens the
file tree steps aside while a preview is open.

Which mode opens is your own per-repository default (**Static**, **Interactive**
or **Ask each time**), set under **HTML previews** in the repository's settings.
It belongs to you alone; `.syrus.yml` and repository content cannot set it. The
mode switch on a preview overrides it for that preview only. Repository file
previews are always private.

## HTML links in chat

A link in a chat message or tool card that points at an `.html`/`.htm` file in
the attached repository's chat workspace, or at a file of one of this chat's own
preview panels (optionally pinned with `?version_id=`), opens in a **HTML
preview popup** instead of navigating to raw bytes or away from Syrus. Ordinary
external links, links into other chats or repositories, and non-HTML files keep
their existing behavior.

The popup is trusted Syrus chrome around the same isolated frame used by Files:
the **Static**/**Interactive** badge, mode switch, **Reload**, permission
prompts, an **Open source** link (the raw file at the previewed revision) and
**Close**. Repository links use your per-repository default (**Ask each time**
prompts first); panel links open interactive by default like mockups. Static
previews never ask. The preview is pinned to the revision it opened at, shown in
the toolbar; **Reload** re-reads the live checkout. A file that was renamed or
deleted, a panel version that no longer exists, or a repository you can no
longer access shows a message instead of a preview.

Closing the popup (Close, Escape, or the backdrop) cancels pending permission
requests and ends the preview session: "for this preview session" grants stop
working, and reopening the link starts a new session. "Always allow for this
repository" grants are not affected. The popup is full screen on narrow screens
and traps focus while open.

Preview panels reuse `SYRUS_PREVIEW_BASE_DOMAIN`. See [Preview
Environments](preview_environments.md). Internal storage, proxy, authentication,
payload, exporter, and viewer-extension details live in [preview-panel
architecture](../../docs/engineering/architecture/preview-panels.md).

In a read-only shared chat (`/chats/shared/<token>`), links to the shared chat's own mockup panels open the same way; repository file links are not available there.
