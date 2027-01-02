# Primary sidebar navigation

The primary sidebar lists top-level destinations (Dashboard, Repositories,
Schedules, Team, plus pages contributed by enabled plugins). Each user can
customize it; preferences are stored per user and only affect the sidebar, not
routes.

## Actions

Press **>** or choose **Open Actions** beside **Go to…**. In Go to…, type
**>** at the start of a search to switch modes. The shortcut uses the
character your keyboard produces. Turning off Go to shortcuts also turns
off the global Actions shortcut. Both buttons remain available.

Search by command name or alias. **In context** uses the current page,
focused item or selection. **Global** shows workspace commands and **Recent**
shows commands used in this session that are still available. In **All**,
**Choose a target** lets you search for a different eligible record.

Check the identifiers beside the action. Use the arrows and **Enter** or tap
a row. Some actions run immediately. Others ask for details, require explicit
confirmation or open their own screen. **Esc** backs up one step or closes
the palette. **Backspace** in an empty search backs up, then switches to
Go to…. You can also choose **Switch to Go to…**.

## Go to… dialog

Press **G** or click the **Go to…** magnifying glass in the sidebar header
to open quick navigation. It sits just before **Report a bug** or, in a narrow
sidebar, **More actions**. In the collapsed sidebar, choose the navigation arrow.
On mobile, tap the search icon in the header. The dialog lists the pages you can
use, including enabled plugins' pages and, for admins, admin pages. Pages you
hid from the sidebar stay reachable. The sidebar **Search…** field and its
`/` and Cmd/Ctrl+K shortcuts are unchanged.

Press **?** to see keyboard shortcuts. When Go to shortcuts are enabled,
**Global** lists **Go to…** with the **G** key.

- Tabs: **All**, **Navigation**, **Epics**, **Jobs**, **Chats**, plus any tabs
  enabled plugins add. Click a tab or press **Tab** / **Shift+Tab**; your
  query stays.
- **↑** and **↓** move through results, **Enter** opens the selected one, and
  **Cmd/Ctrl+Enter** opens it in a new tab. **Esc**, the close button or a
  click outside closes the dialog and returns focus to where you were.
- **F6** (Shift+F6 backwards) moves focus between the search field, the
  selected row's tools and the tabs.
- **G** does nothing while you type, compose text with an input method, use a
  terminal or code editor, or have another dialog open, and ignores held keys.
  Choose **Turn off Go to shortcuts** in the dialog footer to disable both
  **G** and the favorite shortcuts for your account across devices. Open
  the dialog with the **Go to…** button to turn them back on. Arrow keys and **Enter**
  work either way.

Go to… only navigates. It does not start chats or run actions.

### Finding a destination

Use the separate **Go to…** button when you know where you want to land.
For example, press **G**, type `epics blocked`, check **Dashboard › Epics**
under **Navigation**, then press **Enter**. For the Jobs folder, use
`jobs blocked`. Switch to **Jobs** to search individual Jobs instead.
The sidebar **Search…** field still opens full search.

Try these searches in **All**. Results depend on your permissions and
which plugins are enabled.

| What you remember | What to type |
| --- | --- |
| A Job, Epic or Chat | Part of its title, or a reference such as `JOB-42`. Use the prefix when several records share a number. |
| A repository or file | `owner/name`, the repository name with `documents`, or a file name such as `rollout.md`. |
| A Design Doc or video walkthrough | `DOC-12` or `WALKTHROUGH-7`. The walkthrough opens in its Chat. |
| A monitor, target, shared module, data check or scheduled task | Part of the name, such as `nightly`. Check the parent label before opening a match. |
| A person or coworker | A display name or `@handle`. |
| An incident, insight, briefing topic or saved mockup | Words from its title. |
| An agent session, running terminal or Kubernetes cluster | A reference such as `SESSION-12`, your terminal name, or a cluster label if you administer clusters. |

Direct lookups work with Global Search off. With it on, try a phrase from
a Chat message or a test name from Test Insights. Each Chat appears once.
Open the match to jump to the best message. Star it to return to the Chat
itself. A title, reference and indexed text pointing to the same destination
produce one row. Choose **View all search results** for a wider search.

Review, Calendar and Memories lead to their pages. To inspect a review,
event or memory, continue inside that page. Opening a result never approves
work, runs a task or starts a terminal.

### Keyboard tips

To reorder without a mouse, clear the field on **All**, then press **F6**
until **Edit** has focus. Press **Enter**, move to the favorite with the
arrow keys and press **Shift+↑** or **Shift+↓**. Press **Esc** twice to
leave editing and close. Reopen to check the new numbers.

A browser, operating system or screen reader may take **F6** or a number
combination before Syrus receives it. This can vary by keyboard layout.
Use the **Go to…** button and arrows, or tap the row. If a number stops
working, check the saved order and your access before trying again.
An unavailable shortcut stays empty until you reorder or regain access.

### Recent destinations and ranking

Clear the query to see **Favorites** in your chosen order, up to five
**Recent** destinations, then **Navigation**. Each tab shows its own matches
without duplicates. Destinations disappear when you lose access or their
plugin is disabled.

With a query, exact identifiers and explicit paths take priority. If two
folders are called **Blocked**, visiting Jobs often can put its folder first.
Visiting the Design Docs folder directly can reverse that order. Typing
`docs blocked` selects the Design Docs match even if the Jobs folder is a
favorite. Ranking never changes your favorite shortcuts.

Visiting a repository tab favors its folders in that repository only.
When a tab supports links to individual records, opening two different
records puts both in **Recent**, with the last one you opened first.

Go to… learns across devices from your foreground visits and choices in
the dialog. Refreshes and background renders add no visits. It keeps counts
and timestamps for up to 100 destinations per account, without saving queries,
URLs or individual events in your navigation history. Counts halve every
14 days. After 90 days without activity a destination stops contributing
and is removed on your next visit. Favorites remain saved.

### Favorites

Select the star beside a destination to save it without opening it. Press
**F6** to reach the selected result’s star with the keyboard. A filled star
removes the favorite. Clear the query to see favorites first, in your saved
order. Each tab shows only matching favorites.

Press **Ctrl+Shift+1** through **Ctrl+Shift+9** on the number row to open
a saved position from an ordinary page or anywhere in the Go to dialog
outside edit mode, including its search field. Use the same physical keys
even if Shift produces symbols on your layout. If your system reserves a
combination, use the arrow keys and **Enter**. Filtering and ranking keep
the same numbers. Other text fields, editors and terminals keep their own keys.
If the destination changes or access cannot be verified, the shortcut
opens nothing. Check the current order in Go to before trying again.

On **All**, clear the query and choose **Edit**. Drag a row, use its move
buttons, or press **Shift+↑** or **Shift+↓** in the search field. Changes
are saved to your account across devices. **Esc** leaves editing first.
Press it again to close the dialog.

Unavailable destinations disappear and keep their positions. Moving a
favorite reclaims gaps in the visible list. If access returns, displaced
favorites reappear after the visible ones. If another device changes the
list during an edit, check the refreshed order before trying again.

## Go to… live results

Typing filters pages on every keystroke and adds results from the sources
that apply to the query and tab, such as Jobs, Epics, Chats and any enabled
plugin. Results appear as each source answers, so a slow source never holds
back pages you can already open.

- A slug or number (`JOB-4812`, `job4812`, `job 4812`, `4812`) is looked up at
  once. Other text is sent after a short pause of about 150 ms. Pressing
  **Enter** while a lookup is still running opens its answer, never a row from
  a previous query.
- Names, aliases, breadcrumbs and abbreviations match (for example `lq` for
  Landing queue, or `docs blocked` to pick the Blocked folder under Design
  Docs). An exact identifier ranks first, then exact names and aliases,
  breadcrumb matches, prefixes, fuzzy matches and finally text found only
  inside content. The repository you are viewing is preferred but never hides
  others.
- The best match is selected until you press **↑** or **↓**. From then on your
  selection stays on the same destination and rows already shown do not move
  under your pointer when more results arrive.
- Each tab shows only its own category. A Jobs smart folder is **Navigation**;
  the Jobs inside it are **Jobs**.
- The same destination found by several sources appears once. Content hits
  show a short excerpt and, where supported, open at the matching message.
- A source that is slow or failing never blocks the others. The list says
  when results are still loading, when some could not be loaded, or when
  search is temporarily unavailable. Pages remain usable in every case.
- A source with its own advanced search can add a final **View all search
  results** row.

## Go to… documents and Runs

In **All**, enter part of a repository document title or filename to open
that file’s read-only details. The link still works when newer uploads move
the file to another page. In **All** or **Jobs**, enter a Run ID such as
`RUN-123` to see its status, parent Job and Workflow. The Job link opens
the full Job. Transcript access remains separate.

These lookups work without Global Search and skip file contents and
transcripts. Saved destinations are checked against your current access.
If a record disappears, its link never opens a different file or Run.

## Smart folders in Go to…

Search **All** or **Navigation** for a built-in or personal smart folder from
any page. The parent shown next to each result distinguishes folders with the
same name. Type `jobs blocked` or `epics blocked` to narrow the results.
Repository folders show the repository they open. Only folders you can access
appear, even when their sidebar section is collapsed or hidden.

## Repository pages and Job views in Go to…

Search **All** or **Navigation** for a repository, its pages and the tabs
enabled plugins add to it. Equal names stay distinct: `documents` lists the
Documents page of each repository you can open, with the repository shown next
to it, and the repository you are viewing comes first. Add part of a name to
narrow it, for example `documents alpha`. Repository settings appear only for
repositories you administer.

Name a Job to open one of its views, for example `job 42 runs` for its
Workflows and Runs, or `job 42 source`. A saved destination stays attached to
the repository or Job it was saved for; switching repositories never retargets
it. A page or tab disappears when the plugin that provides it is disabled, the
parent is deleted or you lose access.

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
