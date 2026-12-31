# Primary sidebar navigation

The primary sidebar lists top-level destinations (Dashboard, Repositories,
Schedules, Team, plus pages contributed by enabled plugins). Each user can
customize it; preferences are stored per user and only affect the sidebar, not
routes.

## Go to… documents and Runs

In **All**, enter part of a repository document title or filename to open
that file’s read-only details. The link still works when newer uploads move
the file to another page. In **All** or **Jobs**, enter a Run ID such as
`RUN-123` to see its status, parent Job and Workflow. The Job link opens
the full Job. Transcript access remains separate.

These lookups work without Global Search and skip file contents and
transcripts. Saved destinations are checked against your current access.
If a record disappears, its link never opens a different file or Run.

## Admin destinations in Go to…

Only admins can look up admin records through Go to…. Search by user name,
Syrus or GitHub handle, team name, maintenance task title or key, or installed
plugin name. You can use a plugin’s translated name or its default name.
A bare number checks user, team and maintenance task IDs. If a query like
`team 42` also matches a name exactly, the ID match comes first.
Use `process 42` for a process record ID. Saved destinations are checked
again for access and availability. Disabling a plugin removes its own
destinations while keeping its core management page available to admins.

## Go to… lookup

Search Jobs, Epics and visible Chats by title, or find a repository in All
by name or `owner/name`. The current repository gets preference among equal
matches. Other accessible repositories remain in scope. Empty Jobs, Epics
and Chats tabs offer recently updated records. These lookups work without
Global Search and do not search prompts, descriptions or messages.

## Order

`sidebar_nav_order` is the user's preferred ordering of nav item ids. Items
not in the list keep their default position after the ordered ones.

## Hidden items

`sidebar_nav_hidden` is a per-user list of nav item ids to leave out of the
sidebar (expanded, collapsed, and the mobile drawer). It is a *hidden* list
rather than an enabled list, so newly added plugin pages appear by default.

- `dashboard` is never hideable. It is stripped on write, never returned, and
  ignored by the sidebar even if present.
- Unknown ids are ignored when rendering.
- If the active route belongs to a hidden item, the item is simply not shown;
  there is no redirect.

## Edit mode

Open the account menu at the bottom of an expanded sidebar or mobile drawer and
choose "Customize sidebar" to enter edit mode. A collapsed sidebar does not show
this action; hover to open the expanded peek, where the account-menu action is
available. Edit mode shows the enabled items and a "Hidden" list below them.
Every item except Dashboard has a keyboard-accessible hide/show button that moves
it between the lists; enabled items can be dragged to reorder. Click "Done" to
exit. Changes are saved immediately. To restore hidden items, enter edit mode and
use each item's show button. Static elements (New Chat, Search, user menu) are not
editable.

## API

`PATCH /api/v1/app/sidebar_nav_order` accepts optional `order` and `hidden`
arrays of strings (sanitized to unique strings) and returns both
as `sidebar_nav_order` and `sidebar_nav_hidden`.

- Omitting `hidden` leaves the hidden list unchanged.
- Omitting `order` leaves the order unchanged.

Both values are also exposed on the current user in the app bootstrap payload
as `sidebar_nav_order` and `sidebar_nav_hidden`.

## Go to… by identifier

Use a record's identifier to find it without a search index. For example,
`JOB-123`, `job123` and `job 123` refer to the same Job. A number alone
can match several record types. Check the prefix before opening a result.
Only accessible records with a destination appear. Saved links are checked
again when resolved, including links supplied by enabled plugins. If a lookup
fails, results from other prefixes can still appear. Retry to refresh partial
results.
