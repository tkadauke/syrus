# Whiteboard

The `whiteboard` plugin (`plugins/whiteboard/`) adds a shared Excalidraw
canvas per chat, plus MCP drawing tools so chat agents can sketch alongside
operators. It is default-ON, customer-facing, category `agent_capability`,
`disableable: true`, providing `chat_mcp_tool_set: "Whiteboard::ChatToolSet"`,
`workspace_tab: "Whiteboard::WorkspaceTabs"`,
the ChatIntegration family capabilities `media_sources`,
`payload_contributors`, and `prompt_injectors`.

## Actions on the active board

Choose **Actions** beside the board title or press `>` outside a text field.
Save a named snapshot, rename the board, fit or zoom the canvas, or undo
and redo edits. Select shapes to export a PNG or SVG, duplicate them, or
delete them. Delete and Clear canvas ask for confirmation. Clearing saves a
recovery snapshot first. Changing the selection cancels a pending deletion.

## Schema

- `whiteboard_boards` (renamed from `whiteboards` in a later migration to
  carry the plugin's own table prefix, per `bin/check-plugin-model-namespaces`)
  — one row per `chat_session`, via `Whiteboard::Board`. Carries `scene_json`
  (Excalidraw `elements`/`appState`/`files`), an integer `version` for
  optimistic concurrency, and `last_edited_at`.
- `whiteboard_snapshots` — named point-in-time copies of a scene
  (`Whiteboard::Snapshot`), one row per save. `snapshot_kind` is one of
  `manual` (explicit `save_canvas` call), `auto_clear` (taken automatically
  before `clear_canvas` empties the board), or `auto_before_load` (taken
  automatically before `load_canvas` replaces the board in `replace` mode).

`ChatSession has_one :whiteboard` / `has_many :whiteboard_snapshots` are
**not** core associations — the plugin injects them at boot via an `always`
effect (not `while_enabled`), because disabling the plugin should stop the
canvas from being drawn on without deleting boards/snapshots that already
exist; those still need to be cleaned up when their chat is deleted
regardless of plugin state. `Whiteboard::DataCleanup` registers both
deletions with core's `Syrus::DataCleanup` registry for that reason.

MySQL 8 cannot default a JSON column, so `Board#seed_empty_scene_json`
(an `after_initialize` callback on new records) seeds `EMPTY_SCENE` — an
empty `elements` array with `appState`/`files` hashes — the same pattern
other JSON-column models in this codebase use.

## Canvas model and mutation (`Whiteboard::Canvas`, `Whiteboard::Board`)

Every MCP tool that changes the scene goes through `Canvas.mutate`, which:

1. Locks the `Board` row (`lock!`) inside a transaction — every tool call is
   serialized per chat, so two concurrent agent draws (or an agent draw
   racing an operator's own edit through the REST PATCH) can't silently
   clobber each other.
2. Deep-dups the current scene, yields `(elements, scene)` to the caller's
   block to mutate in place, then re-validates the element count against
   `Whiteboard::Board::MAX_ELEMENTS` (1000) — over the limit raises
   `Canvas::ElementLimitExceeded`, surfaced to the agent as a tool error
   rather than a hard failure.
3. Persists the new `scene_json`, increments `version`, stamps
   `last_edited_at`, and broadcasts the updated scene over `AppEvents`
   (`resource: "chat"`, `changed: ["whiteboard"]`) so every connected
   browser tab updates live.

`Canvas` also owns Excalidraw element construction: `shape_element` (
rectangle/ellipse/diamond, plus a `sticky` pseudo-type that renders as a
yellow rectangle with an amber border), `line_element`/`freedraw_element`
(point-array based), `frame_element`, `embed_element`, `image_element` (with
a paired `file_record` for the binary-files map), `text_element`, and
`bound_label_element` (a separate `text` element bound via `containerId` —
Excalidraw has no native "label" field on a shape). `base_element` fills in
every visual-style default (`opacity`, `strokeWidth`, `strokeStyle`,
`roughness`, `fillStyle`, etc.) explicitly, because Excalidraw's
`updateScene` broadcast-apply path takes elements as-is without normalizing
them — omitting these renders the element invisible even though a page
*reload* (which goes through `initialData`, which does normalize) would look
fine. `remove_element!` also strips dangling `boundElements` references and
deletes any arrow bound to the removed element;
`recalibrate_bound_arrows!`/`recalibrate_arrow!` re-derive a bound arrow's
geometry from its endpoints' current edges after a move. Axis-aligned
rectangles (including stickies), ellipses, and diamonds use their respective
outline intersections. Rotated, malformed, or unsupported elements retain the
safe center-to-center fallback used by older scenes.

## MCP tools (`Whiteboard::ChatToolSet`)

Fifteen tools, all tier `:deferred` (available in every chat once the
deferred tool tier loads — no feature flag or role gate beyond that):

- **`read_scene`** — returns the current scene (cheap; recommended whenever
  the operator references something they drew or moved).
- **`draw_shape`** / **`draw_text`** / **`draw_line`** / **`draw_arrow`** /
  **`draw_freedraw`** / **`draw_frame`** / **`draw_embed`** /
  **`draw_image`** — append one high-level element. `draw_arrow` produces a
  *bound* arrow whose endpoints meet the visible edges of supported shapes
  and track them as they move or resize. Its optional `label` creates a
  visible Excalidraw text element bound to the arrow, so it moves with the
  connector and round-trips with the scene. Raw `update_scene` remains
  available for advanced geometry.
- **`move_element`** / **`delete_element`** — mutate or remove an existing
  element by id.
- **`update_scene`** — full-scene replacement, reserved for cases the
  high-level tools can't express (an Excalidraw feature with no dedicated
  tool, or a genuine full-scene swap).
- **`save_canvas`** — snapshots the current scene as `kind: "manual"`.
  Successful results include the snapshot id, optional name, element count,
  chat id, and canvas version. Empty canvases return `saved: false` with the
  attempted name, chat id, current version, and a reason instead of creating
  a snapshot.
- **`clear_canvas`** — auto-snapshots the current scene (`kind:
  "auto_clear"`) before clearing, when non-empty, so a clear is always
  recoverable via `load_canvas`.
- **`load_canvas`** — restores a saved snapshot, in one of two modes:
  **merge** (default) deep-copies the snapshot's elements with **freshly
  generated ids** (`remap_snapshot_elements`, which also remaps every
  internal reference — `containerId`, `frameId`, `groupIds`,
  `boundElements`, `startBinding`/`endBinding`) and appends them to the
  current scene, so loading the same snapshot twice never collides ids;
  **replace** auto-snapshots the current scene first (`kind:
  "auto_before_load"`, when non-empty) and then swaps the whole
  `elements`/`appState`/`files`. Successful transcript cards link to the
  Whiteboard and Media tabs, render both the loaded snapshot and any pre-load
  backup as expandable thumbnails, and show the selected mode and resulting
  canvas version. Missing snapshots and invalid modes render as structured
  errors with the attempted snapshot id and mode.

Tools do **not** persist a separate structured `tool_use` row in the chat —
the agent's own stream-json `log_sink` already emits an abbreviated
`tool_use` line (e.g. `● draw_shape(rectangle)`) per MCP call; an earlier
version double-logged this and was simplified.

## Chat surface integration

- **Workspace tab** (`Whiteboard::WorkspaceTabs`) — `whiteboard.canvas`,
  available in every chat unconditionally (matching the tab's previous
  hardcoded presence before it moved into this plugin). The frontend
  (`WhiteboardTab.tsx`) renders the Excalidraw canvas and owns its own
  fullscreen state as a fixed full-viewport portal into `document.body`
  (Escape or the toggle exits) — the `workspace_tab` extension point only
  hands a component `payload`, with no fullscreen prop/callback on that
  contract, unlike the old core-threaded layout-shift approach.
- **Chat payload** (`Whiteboard::PayloadContributor`) — adds a top-level
  `whiteboard: { version, elements, appState, files, loaded }` key only when
  the request explicitly asks for it (`include_whiteboard` param). The same
  opt-in controls the snapshot count, avoiding whiteboard queries during
  ordinary chat polling. The scene endpoint uses version ETags, supports a
  version-only field selection, and loads embedded files through its separate
  `/files` endpoint. The MySQL scope uses an explicit `FORCE INDEX` hint on
  `chat_session_id` — MySQL picks a worse plan without it on chats with many
  rows.
- **Chat media source** (`Whiteboard::MediaSource`) — registers the
  `"snapshot"` chat-media kind (`snapshot:<id>` refs), so a snapshot can be
  attached to a Job proposal like any other chat attachment
  (`attach_chat_media` creates a `pending_snapshot` `JobAttachment`).
  `chat_media_panel` feeds the media tab's whiteboard section: every
  snapshot plus a `whiteboard_has_unsaved_content` flag (true when the live
  canvas has non-deleted elements and either no manual snapshot exists yet,
  or the board was edited after the latest manual snapshot was taken).
  `chat_media_context` reports the live element count so an agent deciding
  whether to `save_canvas` can tell an empty board from one worth saving.
- **Tool cards** — successful `save_canvas` results and the automatic snapshot
  created before `clear_canvas` lazily fetch the saved scene and export it to
  SVG for an inline thumbnail and full-size preview. The cards show the
  snapshot reference, canvas version, and available snapshot details, and link
  directly to the chat's Whiteboard and Media tabs. An empty-canvas clear is
  identified without presenting a snapshot. Loading and rendering failures
  retain the snapshot metadata and show a localized fallback. Tool inputs and
  results continue through the shared chat tool-card redaction path before
  rendering.
- **System prompt section** (`Whiteboard::PromptSection`) — injects the
  whiteboard's usage guidance into the chat agent's system prompt: use it
  only when the operator explicitly asks for a canvas/diagram/sketch, prefer
  the high-level draw tools over raw `update_scene`, and prose still wins
  for lists/decisions/code references while canvas wins for spatial
  relationships.

## REST endpoints

`Api::V1::App::ChatWhiteboardsController` (`GET`/`PATCH
/api/v1/app/chats/:id/whiteboard`) backs the operator-facing (non-agent)
editing path. `PATCH` takes `elements`/`appState`/`files` plus an
`expected_version` — under `chat_session.with_lock`, a version mismatch
returns `409 Conflict` with the current server state rather than silently
overwriting concurrent changes (the same optimistic-concurrency contract
`Canvas.mutate`'s row lock enforces for the MCP tool path, just expressed as
an explicit client-supplied version instead of always-succeeds-because-
serialized). Exceeding `MAX_ELEMENTS` returns `422`.

`Api::V1::App::WhiteboardSnapshotsController` exposes list/show/create under
`/api/v1/app/chats/:chat_id/whiteboard_snapshots`, mirroring
`Whiteboard::Snapshot.create_from_scene!`'s validation (`ArgumentError` →
`400`, `ActiveRecord::RecordInvalid` → `422`).

## What's not here

Whiteboard snapshots are collaboration artifacts, not source files — the
plugin does not push scene state into repository code or PR diffs. Important
implementation decisions made while sketching should still be captured in
Jobs, Epics, or repository docs, not left to live only as canvas state.
