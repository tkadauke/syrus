# Preview Panels

Preview panels let a planning-mode chat agent build and show a live HTML/CSS/JS
mockup, Markdown note, PDF, SVG, or raster image directly in the operator's
chat sidebar, without ever writing to an attached repository checkout. Unlike [Preview
Environments](preview-environments.md), which proxy to a running process
spawned from a PR branch, a preview panel just serves ActiveStorage-attached
static files — there is no process behind it. A chat can have several panels
open at once, each independently closeable, which is why `PreviewPanel` is a
`belongs_to :chat_session` model rather than a per-chat singleton like the
other workspace tabs.

## Model and mutation path

`PreviewPanel` (`belongs_to :chat_session`) has an `open`/`closed` state and a
derived URL, `preview_url(base_domain, scheme: "http") =
"<scheme>://preview-panel-<id>.<base_domain>"`. The chat payload serializer
(`ChatSerialization#preview_panels_json`) passes `scheme: request.ssl? ?
"https" : "http"` so the returned URL always matches the scheme of the page
embedding it — an `http://` URL inside an `<iframe src>` on an https page is
blocked by browsers as mixed active content, even though the same URL loads
fine via direct top-level navigation. `PreviewEnvironment#preview_url` has the
identical hardcoded-`http://` shape but is only ever opened via direct
top-level navigation (never embedded), so it doesn't need the same fix.

File attachments live one level down, on `PreviewPanelVersion` (`belongs_to
:preview_panel`, `has_many_attached :files`, ordered newest-first by
default) — one row per published revision, following the same append-only
pattern as `WhiteboardSnapshot`. Each version stores its selected
`entry_file`, defaulting to `index.html` for old and HTML-first panels.
`PreviewPanel#current_version` is the first (newest) row;
`PreviewPanel#file_for(relative_path, version: nil)` resolves a file within a
version, defaulting to the current one. A blank/root path resolves to the
version's stored `entry_file` and falls back to `index.html`. Retention is
indefinite — same cost/retention posture as ordinary attachments; there is no
pruning job. `PreviewPanel::Service` is the sole sanctioned mutation path:

- `open!(chat_session:, title:, files: {}, entry_file: "index.html")` —
  creates an open panel and its first version.
- `#update!(files:, entry_file: "index.html")` — publishes a new
  `PreviewPanelVersion` snapshot from the given files via
  `PreviewPanel#create_version!`. Prior versions and their
  attachments are left intact and stay servable by id — this is what makes
  version history possible, unlike the model's old purge-and-reattach
  `replace_files!` behavior.
- `#close!` — transitions the panel to `closed`.
- `#update_visibility!(visibility)` — switches `PreviewPanel#visibility`
  between `"private"` (the default) and `"public"`. See "Sharing" below.

Every mutation broadcasts an `AppUserChannel` app event
(`resource: "chat"`, `changed: ["preview_panels"]`) so the chat sidebar
updates live.

## Routing: `PreviewProxyMiddleware`

`PreviewProxyMiddleware` gets a `preview-panel-<id>.<base_domain>`
host-matching branch alongside its existing `preview-<job_id>` (running
process) branch. For a panel request it looks up the `PreviewPanel` by
id and serves it when it is open or when a registered
`preview_panel_retention` provider reports that a durable plugin record still
references it. The latter lets published mockups outlive their transient chat
tabs without teaching core about the mockups model. Other closed panels remain
unavailable. The middleware then resolves the requested version by
id, checks access (see "Sharing" below), resolves which `PreviewPanelVersion`
to serve from an optional `?v=<version_id>` query param (defaulting to
`panel.current_version`, the latest, when absent or when the id doesn't
belong to the panel), resolves the request path against that version's
attached files by their stored `relative_path` blob metadata (ActiveStorage
sanitizes `/` out of plain filenames, so lookup can't use `blob.filename`),
defaulting a blank or root path to the version's stored `entry_file`, and
streams the matching blob with an inferred content type. Versions that do not
have an explicit entry still use `index.html`. It builds a `PreviewSession`
(see "Preview sessions and execution policy" below) and serves every header
from its policy; only the process-proxy branch still uses the permissive
`PREVIEW_CSP`, because a running app has to reach its own backend. Origin isolation (a distinct subdomain per
panel, not same-origin-with-sandbox) is required because a sandboxed
iframe's restrictions only protect framed content, not a browser tab
navigated directly to a copied preview URL.

## Repository HTML previews

Checked-in HTML opened from the Files workspace reuses the same engine rather
than a second serving path. `ChatHtmlPreview.publish!` stores the relay's jailed
bundle (see [coding workspace relay](coding_workspace_relay.md#html-previews))
as a `PreviewPanelVersion` on a `PreviewPanel` with `source_kind:
"repository_file"` (one panel per chat + file path, `source_revision` on each
version, newest three kept). That makes the existing origin isolation, token
binding, execution policies, grant authority and broker apply unchanged, and
"replace the session when the ref moves" is just a new version and a new token.

Differences from mockup panels: they are excluded from the chat's mockup tab
list (`PreviewPanel.mockups`), can never be made public (model validation plus
controller guard), are not reachable through the chat's mockup endpoints, and
`explicit_mode_required?` makes the token endpoints refuse a request without
`mode` instead of defaulting to interactive. The mode itself comes from
`RepositoryPreviewPreference` (per user and repository, written only through
`/api/v1/app/repositories/:id/preview_preference` for the signed-in user).

## HTML links in chat

`MessageCards.resolveChatHtmlLink` classifies a clicked chat link (message
markdown, autolinks and tool-card markdown share one handler) before the source
preview. `chatHtmlLinks.ts` accepts only (a) a link
`resolveWorkspaceFileLink` already ties to this chat's attached repository whose
path is plainly relative and ends in `.html`/`.htm` (query/fragment stripped,
`..`, `.`, empty segments, backslashes and NULs rejected, external and
protocol-relative origins never match), or (b) a same-origin
`/api/v1/app/[chats/<this chat>/]preview_panels/<id>/files/*.html` link for a
panel in the chat payload. `ChatHtmlLinkModal` is the trusted shell (`Modal`
focus trap, Escape, full screen below `sm`) around `RepositoryHtmlPreview`
(repository links, jailed relay snapshot, user's mode default) or
`HtmlPreviewFrame` directly (panel links; server `execution_mode`, default
interactive). Authorization is entirely server-side: the existing
`coding_html_preview`/panel endpoints return 403/404 for revoked access, missing
files or missing versions and the popup renders those as messages.

Both popups mount with `endSessionOnUnmount`: closing unmounts the frame, the
`PreviewBroker` is destroyed (pending requests cancelled, late answers dropped)
and `DELETE /api/v1/app/preview_capabilities/sessions/:viewer_id` revokes this
user's live `session` and unused `once` grants for that viewer. Each popup mount
generates a new viewer id, so session authority cannot be inherited by a reopened
link; `always` grants are bound to user + repository and are untouched.

## Preview sessions and execution policy

`PreviewSession` (`app/services/preview_session.rb`) is the shared,
origin-isolated HTML preview engine. A session is a frozen value binding an
entry file, a jailed `ContentSource`, the source revision (for panels, the
`PreviewPanelVersion` id), an access scope (`public` or `token`, from panel
visibility), an owner (the chat session), an execution mode, an expiry and the
disposable origin it is served from. `PreviewSession::ForPanel.build` creates
one per request; later work can add sources such as repository snapshots
without touching the middleware.

- Content sources: `ContentSource::AttachmentBundle` (one version's attached
  files, matched exactly by stored `relative_path`) and `ContentSource::Directory`
  (real-path jailed; symlinks that resolve outside the root raise `Forbidden`).
- `PreviewSession::PathJail` rejects `..`, percent-encoded traversal, NUL and
  backslashes with `Forbidden`, which the middleware turns into a 403. A missing
  file is a 404.
- `PreviewSession::Policy` (`Static`, `Interactive`) is the single source of the
  CSP, `sandbox` token list, `Permissions-Policy`, `Referrer-Policy: no-referrer`,
  `X-Content-Type-Options: nosniff` and `Cache-Control`. Static is
  `script-src 'none'` with an empty `sandbox`; interactive adds
  `allow-scripts` only. Both set `connect-src`, `frame-src`, `form-action`,
  `worker-src` to `'none'` and a CSP `sandbox`, so a directly navigated preview
  URL is as confined as the framed one. Never add `allow-same-origin`.
- The mode comes from the `?mode=static|interactive` query param; unknown values
  fall back to `interactive`, the mockup default. The payload exposes
  `execution_mode` and `execution_modes` (mode to iframe `sandbox` string) so
  the frame uses the server's policy, and `PreviewModeControl` in
  `WorkspacePanels.tsx` renders the toggle outside the iframe.
- Credentials: the only cookie a panel origin receives is the host-only
  `_syrus_preview_panel_access` token cookie (HttpOnly, no `Domain`); the panel
  branch never proxies to or forwards request headers to the Syrus app.
- No schema change: version history, visibility, exports and access tokens are
  untouched.

## Capability broker (interactive previews)

Interactive previews start with every capability denied and may *ask* trusted
Syrus chrome for narrow authority. The page never holds authority: the CSP,
`sandbox` and `Permissions-Policy` stay the deny-by-default enforcement, and
the server performs what is allowed.

```
page (opaque origin) --postMessage--> PreviewBroker (chrome) --API+token--> server
        ^                                   |  prompt UI (outside iframe)    |
        +------------ reply -----------------+<------ brokered response ------+
```

- **Capabilities** (`PreviewSession::Capability`, one class per kind, no
  switches): `network` and `form_submit` (scoped to HTTP method + destination
  origin), `navigate` (origin), `download`, `clipboard_read`,
  `clipboard_write`, `camera`, `microphone`, `geolocation`, and `external_asset`
  (an origin whose images/styles/fonts/media may load; chrome-initiated only).
  A grant's scope key is exactly that method+origin (or `*`), so a grant never
  stretches to another method, origin or capability.
- **Bootstrap** (`PreviewSession::Bootstrap`, `bootstrap.js`) is injected as the
  first script of interactive HTML, and only when the signed token carries a
  viewer id (i.e. trusted chrome is embedding the frame). Static sessions and
  pages opened without chrome are served byte-for-byte. It shims `fetch`, XHR,
  `sendBeacon`, `window.open`, external link clicks, form submits,
  `a[download]` of blob/data URLs, the clipboard and device APIs into
  `postMessage` requests, and relays `securitypolicyviolation` for blocked
  external assets. It is a convenience layer, not enforcement: a page that
  removes it only loses the ability to ask.
- **Chrome** (`previewBroker.ts`, `usePreviewBroker.ts`,
  `PreviewCapabilityPrompt.tsx`): accepts a message only if
  `event.source === iframe.contentWindow` **and** `event.origin === "null"`
  (a sandboxed frame without `allow-same-origin` always posts from the opaque
  origin), validates the envelope and params, drops replayed request ids, caps
  outstanding requests, and renders the prompt outside the iframe. Denials are
  remembered for the frame's life. Every request is bound to the broker
  instance of one token; tearing down the frame (unmount, mode switch, reload)
  destroys the broker so queued prompts disappear and late answers are never
  posted to a new document.
- **Server** (`Api::V1::App::PreviewCapabilitiesController`): `check`,
  `grants`, `use`, `fetch`. Each derives authority from the signed token plus
  the signed-in user (`PreviewSession::GrantAuthority.for_token`: valid, not
  expired, interactive, panel visible to the user, viewer id present), never
  from page input. `PreviewCapabilityGrant` stores `once` (viewer-bound,
  consumed atomically, 2 minute window), `session` (viewer-bound, expires with
  the token) and `always` (user + repository, or chat when none) grants; a
  denial is not stored.
- **Brokered requests** (`PreviewSession::Broker::Fetch`) are built from
  scratch: no Syrus cookie, Authorization or browser credential exists in the
  request, and `Cookie`/`Authorization`/`Origin`/`Referer`/CSRF/forwarding
  headers the page sets are dropped. `NetworkGuard` rejects non-HTTP schemes,
  URL credentials, the Syrus app host and every preview origin, localhost, and
  loopback/private/link-local/metadata addresses (via `SsrfGuard`). The
  connection is pinned to the addresses vetted at connect time (no second DNS
  lookup), each redirect hop is re-vetted and a redirect to a different origin
  needs its own grant, responses are capped at 5 MB and reduced to
  `content-type`, `content-language`, `content-length`, `etag`,
  `last-modified`, `cache-control`, `expires`.
- **Devices and assets** change what the frame itself may do, which only a new
  document can express. `PreviewSession::TokenMinter` includes a device feature
  or asset origin in the signed token (`dev`, `ast` claims) only when a standing
  grant exists; `Policy` turns them into `Permissions-Policy: camera=*` plus the
  iframe `allow` attribute (`*`, because the sandboxed document is
  opaque-origin) and extra CSP image/style/font/media sources. The chrome
  recreates the iframe with a new token (new disposable origin). Policy sanitizes
  origins before they reach the CSP. Device and asset grants are never one-shot.
- **Permanently unavailable:** top-level Syrus navigation (no
  `allow-top-navigation`), reading local files or the checkout (content is
  jailed to the bundle), unrestricted popups (no `allow-popups`), and service
  workers (`worker-src 'none'`).

Known limits: WebSocket/EventSource/WebRTC stay blocked by `connect-src`;
the shims cannot intercept a page navigating its *own* frame to an external URL
(`location.href = …`), which lands on a sandboxed page with no Syrus
credentials; multipart/file form uploads are not brokered; external assets
load directly in the browser after a grant, so their DNS cannot be pinned.
Syrus's approval system (`Permissions::*`) is not used for grants: its
invariants are about durable, audited agent authority, whereas these are
interactive, frame-scoped user decisions; only its presentation vocabulary
(allow once / for a session / always / deny) is shared.

## Sharing: private vs public visibility

`PreviewPanel#visibility` is `"private"` (the default) or `"public"` — there
is no third "shared with other Syrus users" tier; that would need a much
heavier cross-origin auth exchange for little added value over these two.
"Private" means anyone who can already open the panel's chat session; "public"
is an explicit opt-in that serves the panel to anyone with the URL, matching
the panel proxy's original (unintentionally open) behavior.

The panel subdomain is a different browser origin with no shared session
cookie, so "private" access needs its own plumbing:

- `PreviewPanel::AccessToken` issues a short-lived signed token (panel id +
  expiry) via `Rails.application.message_verifier(:preview_panel_access)` —
  stateless, so there's nothing to persist or prune; `MessageVerifier`'s own
  `expires_in` enforces the TTL. Default TTL is 24 hours, configurable via
  `SYRUS_PREVIEW_PANEL_TOKEN_TTL_HOURS` (same ENV-constant pattern as
  `SYRUS_PREVIEW_BASE_DOMAIN`).
- `POST /api/v1/app/chats/:id/preview_panels/:panel_id/token` mints a token.
  Authorization mirrors whatever already decides a chat is viewable rather
  than a new membership rule: `Current.user.accessible_chat_sessions` (the
  same check `SpaController#require_chat_owner` uses), or the chat's
  `share_token` presented as a `share_token` param (the same proof
  `SharedChatsController` accepts) — so group-chat participation or shared
  links inherit panel access automatically instead of needing a second
  update. Returns 422 for an already-public panel (no token needed).
- The chat frontend (`WorkspacePanels.tsx`) requests this token once when a
  private panel's iframe mounts (`usePreviewPanelAccessToken`) and appends it
  to the iframe `src` as `?token=`, alongside the version `?v=` param. There
  is deliberately no silent background refresh — on expiry the panel just
  stops resolving until the chat is reloaded, which re-mints a fresh token.
- **Token-to-cookie handoff**: a multi-file mockup's follow-up same-origin
  requests (CSS, JS, images, internal links) never carry the original
  query-string token. On the first request that presents a valid token —
  either the `?token=` query param or the cookie from an earlier request —
  `PreviewProxyMiddleware#serve_panel` sets a signed, `HttpOnly`,
  `SameSite=None` cookie (`_syrus_preview_panel_access`) scoped to the
  panel's own `preview-panel-<id>.<base_domain>` origin (no `Domain`
  attribute, so it never leaks to sibling panels or the parent domain).
  Subsequent same-origin requests within that iframe are authorized via the
  cookie without the token being rewritten into every internal link.
  `SameSite=None` requires the `Secure` attribute in modern browsers, so
  this cookie handoff only reliably works over https; over plain http (local
  dev's `lvh.me` default) a private panel's *first* request still works via
  the query token, but purely-cookie-authorized follow-up requests may be
  dropped by the browser.
- `public` panels skip the token/cookie check entirely in
  `PreviewProxyMiddleware#serve_panel` and are always servable.

`PreviewPanel::Service#update_visibility!(visibility)` is the sanctioned
mutation path (validates against `PreviewPanel::VISIBILITIES`, persists, and
broadcasts the same `preview_panels` app event as every other panel
mutation), invoked via `PATCH /api/v1/app/chats/:id/preview_panels/:panel_id`
inside chat or `PATCH /api/v1/app/preview_panels/:id` on chat-independent
surfaces such as the Mockups page.

## Chat sidebar UI

`workspaceTabs.ts` has a `PreviewTab` variant (`preview:<id>`) alongside the
sidebar's other, singleton, static tab kinds. `WorkspacePanels.tsx` renders
one tab strip entry per open panel and, for the active panel, a small toolbar
strip above the viewer, left to right: a version selector dropdown (hidden
when the panel only has one version), a share control (`PreviewShareControl`)
toggling private/public visibility, an export-as-zip button, and an "open in
new tab" button. HTML and HTM entries use a sandboxed iframe whose `sandbox` value comes from
the session policy (`allow-scripts` interactive, empty static; deliberately no
`allow-same-origin`) pointed at the panel's
per-instance subdomain. App-native viewers use same-origin authenticated file
URLs under `GET /api/v1/app/chats/:id/preview_panels/:panel_id/files/*path`
so Markdown text, PDFs, SVGs, and images do not need cross-origin fetches or
preview-subdomain tokens.

Supported entry viewers in the first pass:

- HTML/HTM: existing iframe behavior for interactive mockups.
- Markdown (`.md`, `.markdown`, `.mdown`, `.mkdn`): rendered with the shared
  React `Markdown` component and a Preview/Source toggle matching
  `FilePreviewModal`.
- PDF (`application/pdf`): inline app-origin iframe, with the normal toolbar
  export and open-in-new-tab controls preserved.
- SVG and raster images (`image/svg+xml`, PNG, JPEG, WebP, GIF): image viewer
  with fit-to-screen, zoom out, zoom in, actual-size reset, and transparent
  asset backgrounds (`checkerboard`, `white`, `dark`, `neutral`).
- Unsupported entries: compact source view when the file is text, otherwise
  an inline message plus raw/open and export controls.

The version selector lists `panel.versions` newest-first (each labeled
"Latest" / "Version N" with a relative timestamp); switching versions updates
the viewer metadata, the iframe or app-origin raw URL, the open-in-new-tab
link, and the export link, so all controls always act on whichever version is
currently selected rather than hardcoding the latest. The share control shows
the current visibility, offers a private/public toggle backed by
`PATCH .../preview_panels/:panel_id`, and — only once the panel is public —
a "Copy link" action that copies `panel.url` verbatim (no token needed to
view it). While a private HTML panel's access token is still loading, the
iframe and "open in new tab" link are held back (a pending message and a
disabled affordance, respectively) rather than firing an unauthorized request.
Native viewers render through the app-origin file endpoint and do not need
that token. Chat
payload serialization includes `preview_panels` (`id`, `title`, `file_count`,
`url`, `visibility`, `app_close_path`, `app_visibility_path`,
`app_export_path`, `app_file_base_path`, `app_token_path`,
`current_version_id`, `entry_path`, `entry_content_type`, `entry_viewer_kind`,
`versions` — each `{ id, created_at, entry_path, entry_content_type,
entry_viewer_kind }`, newest-first) so opening or closing a panel, publishing
a new version, or switching visibility shows up live through the existing
app-events refresh path. Closing a tab calls `DELETE
/api/v1/app/chats/:id/preview_panels/:panel_id`, which drives
`PreviewPanel::Service#close!` — the panel actually stops resolving
server-side rather than just hiding client-side, unless a durable plugin record
retains it (for example, a published mockup).

## Exporting a version as a zip

The export button is a plain authenticated link (no client-side blob
assembly) pointed at `GET
/api/v1/app/chats/:id/preview_panels/:panel_id/export`, carrying the
currently selected version's id as `?v=<version_id>` the same way the
iframe/proxy URL does (defaulting to `panel.current_version` when omitted or
when the id doesn't belong to the panel, mirroring
`PreviewProxyMiddleware#resolve_panel_version`). Unlike the sandboxed
`preview-panel-*` proxy origin (which has no auth check at all — see below),
export runs through the normal authenticated `ChatsController` action scoped
via `Current.user.accessible_chat_sessions`, since this is an operator
download action, not part of the iframe's own access model.
`PreviewPanel::ZipExporter` streams every attachment on the resolved
`PreviewPanelVersion` into a `Zip::OutputStream` keyed by each blob's stored
`relative_path` metadata (preserving directory structure), and the controller
sends the result with `send_data(..., disposition: "attachment")` so the
browser downloads rather than tries to render the archive inline. Requires
the `rubyzip` gem (declared explicitly in the `Gemfile` — it was previously
only a transitive dependency of `docx`/`selenium-webdriver`).

## Chat MCP tools (`mockups` plugin)

Planning mode has no Write/Edit tools at all (see `Prompts::ChatSystem`) —
attached repository checkouts are read-only for a planning agent. The bundled
`mockups` plugin (`Syrus::Plugin::ChatMcpToolSet`,
`Mockups::ChatToolSet`) adds a narrow, separately-jailed alternative
scoped only to a preview panel's own scratch directory:

- `write_preview_file(panel_id, path, content)` / `edit_preview_file(panel_id,
  path, old_string, new_string, replace_all:)` — same semantics as the
  harness's own Write/Edit tools (edit requires `old_string` to be unique
  unless `replace_all` is set), but every path is resolved and jailed to
  `<ChatWorkspace.path_for(chat_session)>/previews/<panel_id>/`
  (`Mockups::ScratchDirectory`, mirroring the cleanpath + prefix-check
  pattern `ChatWorkspace#safe_checkout_path` uses for repository paths) — no
  `../` traversal, no absolute paths elsewhere, and `panel_id` is only ever
  taken from a panel the calling chat session actually owns, never
  interpolated from a raw client-controlled string.
- `show_preview(panel_id?, title, entry_file: "index.html")` — without
  `panel_id`, opens a new empty panel via `PreviewPanel::Service.open!` and
  returns its id (there are no scratch files yet for a not-yet-created
  panel's id, so the first call is always empty by construction); write
  files into that panel's scratch directory, then call `show_preview` again
  with the same `panel_id` to publish them. With `panel_id`, walks the
  panel's current scratch directory and calls `PreviewPanel::Service#update!`
  with it, publishing a new `PreviewPanelVersion` snapshot — call repeatedly
  to iterate in place; each call adds to the panel's version history rather
  than overwriting it, so earlier iterations stay servable by version id.
  Requires `entry_file` (default `index.html`) to already exist among the
  scratch files before publishing, and stores that path on the new
  `PreviewPanelVersion` so the panel root and chat sidebar viewer both open
  the selected entry for that exact version.
- `close_preview(panel_id)` — calls `PreviewPanel::Service#close!` and returns
  the closed panel payload. When the panel has been published as a durable
  mockup, the response also includes its `mockup_slug`; consumers can use that
  reference to link to the still-reachable mockup after the transient panel
  tab closes. An unpublished panel has no `mockup_slug` and is no longer
  reachable after closing.

Both "quick interactive widget page" and "freeform layout mockup" go through
the same `show_preview` call — the only difference is what the agent writes
into the scratch directory (e.g. a CDN `<script>`/`<link>` tag for a widget
library inside the generated HTML itself, vs. hand-authored layout). No new
frontend dependency or bundled widget library is needed.

The scratch directory and the panel's attachments persist for the life of
the chat session — cleanup rides along with whatever already garbage-collects
`chat-workspaces/<id>` (`ChatWorkspace.prune_idle!`), rather than a second
cleanup path.

Available only to planning-mode chat sessions (`chat_session.coding?` and
`chat_session.local?` are both false) — Coding Mode and Local Mode already
have real Write/Edit tools against a writable checkout and don't need a
scratch alternative.

## Configuration

Reuses `SYRUS_PREVIEW_BASE_DOMAIN` (see [Preview
Environments](../operations/preview-environments.md#environment-variables)) — no separate
environment variable.

## Handing a mockup to an implementation Job

`show_preview`'s response includes `version_id` (the just-published
`PreviewPanelVersion`'s id). A planning agent that built a mockup can pass
`"preview_panel_version:<version_id>"` in `propose_job`'s `media` array (see
[Chat](../../../config/syrus_docs/chat.md#media-attachments)) to give the implementing agent direct
access to that version's HTML/CSS/JS source, reusing the same
`ChatMediaAttacher` blob-sharing pipeline snapshots and chat images already
go through — one `Document` per attached file, sharing the existing blob
rather than copying it. HTML, Markdown, PDF, SVG, and raster-image panel
entries are all ordinary version files for handoff purposes; Office formats,
videos, notebooks, CSV/table renderers, and Mermaid-specific rendering are
intentionally out of scope for this first pass. No zip/unzip, screenshot, or
browser-automation step is involved. `JobAttachmentContext` frames these files
to the implementing agent as reference material to adapt to the target repo's
own conventions, not boilerplate to copy verbatim.

## Rendering a panel outside chat

Panel routes used to live only under `chats/:id/preview_panels/...`, which meant
a panel could be shown only inside the chat it was opened in.
`/api/v1/app/preview_panels/:id` (`show`, `update`, `files/*path`, `export`,
`token`) serves the same content and sharing controls addressed by panel,
authorized by `PreviewPanel.accessible_to(user)` -- the same rule as before,
just not implied by the URL. `PreviewPanel::Payload` is the one serialization
both surfaces use; only the base path differs.

## Contributing a viewer kind

`PreviewPanel::EntryMetadata.viewer_kind` maps an entry file to the viewer the
frontend renders it with. A plugin adds kinds through the `preview_panel_viewer`
extension point:

```ruby
def self.viewer_kinds
  [ { kind: "mermaid", extensions: %w[.mmd], content_types: %w[text/vnd.mermaid] } ]
end
```

Core's built-in kinds (html, markdown, pdf, image) are checked first, so a
plugin extends the set rather than reinterpreting a file core already knows how
to show. A provider that raises is skipped and the entry falls back to source
text, so a misbehaving plugin cannot take the panel down.

`SharedChatsController#show` includes the chat's mockup panels with `app_token_path` carrying `?share_token=`; `preview_panel_token` and `preview_panel_file` authorize through `preview_panel_access_chat_session`, so `SharedChatRoute` can open panel links without the chat-independent history endpoint.
