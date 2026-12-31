# Primary sidebar navigation

The primary sidebar lists top-level destinations (Dashboard, Repositories,
Schedules, Team, plus pages contributed by enabled plugins). Each user can
customize it; preferences are stored per user and only affect the sidebar, not
routes.

## Smart folders in Go to…

Search **All** or **Navigation** for a built-in or personal smart folder from
any page. The parent shown next to each result distinguishes folders with the
same name. Type `jobs blocked` or `epics blocked` to narrow the results.
Repository folders show the repository they open. Only folders you can access
appear, even when their sidebar section is collapsed or hidden.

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
