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
  are denied. Scripts load only from the published version itself; remote
  script URLs are blocked.
- **Static**: scripts and every other active capability are disabled; the page
  is inert.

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

Preview panels reuse `SYRUS_PREVIEW_BASE_DOMAIN`. See [Preview
Environments](preview_environments.md). Internal storage, proxy, authentication,
payload, exporter, and viewer-extension details live in [preview-panel
architecture](../../docs/engineering/architecture/preview-panels.md).
