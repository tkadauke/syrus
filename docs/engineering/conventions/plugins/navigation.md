# Go to… provider SDK

The [working Library fixture](../../../../spec/fixtures/navigation/library.rb)
registers a sidebar page with a child, a slug, a provider and a translated tab
through the ordinary plugin loader. Run
`bundle exec rspec spec/requests/api/v1/app/navigation_spec.rb` to exercise
it with only that plugin installed. A plugin can ship this contract before any
popup is mounted. No search plugin or shared provider list is required.

## Server providers

Inside `syrus_plugin`, declare `provides navigation_provider: "Library::Books"`.
An array registers multiple classes. Core can use
`Syrus::PluginRegistry.register_direct(:navigation_provider, provider)`.
The registry supplies the plugin name. The provider class supplies three methods.

```ruby
def self.navigation
  { key: "books", owns: %w[slug:BOOK], routes: [ "/books/:id" ],
    categories: [], minQueryLength: 2, pattern: "^[A-Za-z]", order: 20,
    tab: { labelKey: "library:books", order: 5 } }
end

def self.search(query, context)
  visible_books(context.user).matching(query).limit(context.limit).map do |book|
    { id: Syrus::Host::Navigation.slug("BOOK", book.id), matchKind: "prefix" }
  end
end

def self.resolve(ids, context)
  numbers = ids.filter_map { |id| id[/\Aslug:BOOK:([1-9]\d*)\z/, 1] }
  visible_books(context.user).where(id: numbers).map do |book|
    { id: Syrus::Host::Navigation.slug("BOOK", book.id), title: book.title,
      category: "library.books", url: "/books/#{book.id}", slug: "BOOK-#{book.id}" }
  end
end
```

Use the plugin's own authorized relation for `visible_books`. Both methods
must check visibility, including for excerpts. The final destination checks
authorization again. Treat all strings as plain text and render escaped.
Never return callbacks, forms, redirects or paths that create or change data.
Declare only bookmarkable, read-only app routes. Templates accept literal
paths, literal queries and whole `:id` path segments. For example,
`/shelves/:id/books/:id?view=full` matches two nonempty IDs and requires
the exact query. The host drops templates with adjacent placeholders,
embedded placeholders such as `pre:id`, or placeholders in the query.
The host rejects external, API,
encoded and traversal paths. The app shell applies its deployment prefix.

The optional `.available?(user)` gates the entire registration. Supply
`.access_version(user)` for plugin-specific grants. Return a stable revision
that changes when access does. It contributes only to the opaque scope token.
The host also binds that token to the account, role, locale, team and
repository access, enabled plugins and provider metadata. Server requests
check it before and after dispatch. A failed metadata lookup withholds that
provider's discovery hits and owned targets and marks the response partial.
Explicit permission changes invalidate the scope even during a partial failure.
Delegated invocation tokens cannot use this
interactive API because their authority may be narrower than repository access.

The server context provides `user`, `repository_ids`, a validated current
`repository_id` or nil, `page`, `category`, `limit`, a monotonic `deadline`
and `cancelled?`. Current page and repository are hints. Search across
authorized repositories unless the provider specifically needs a current
parent. Limit queries to 256 characters and batches to 40 IDs. Operations
must be interruption-safe and finish within 400 ms, with one second total
for discovery and owner lookups per request. Mixed-owner requests divide
remaining time among outstanding batches, up to 400 ms each.

Each catalog pass shares 150 ms among metadata lookups, with at most 100 ms
for any one registration. Keep metadata inexpensive and interruption-safe.
The initial catalog and the final access check each have their own allowance.
A lookup that times out or runs out of budget contributes no targets.

Skip unknown, malformed, deleted or unauthorized IDs silently. Return an empty
array for a normal miss. An exception or timeout marks the batch failed and
other owners may still contribute.

## Categories and targets

All (`all`) includes every eligible provider. Navigation (`navigation`) includes
pages, children and folders. Epics, Jobs and Chats (`epics`, `jobs`, `chats`)
contain entities. A Jobs folder belongs in Navigation. Omit categories and
tab for All-only results with category `all`. A tab adds the provider ID
(`plugin.key`) to its categories. Other sources can opt into that enabled
tab by ID. Tabs follow the five standard categories. Ties in numeric order
sort by provider ID. Supply i18next keys in English, German and Latin. Use
patterns of at most 128 ASCII characters, for example `^JOB-[0-9]+$`.
Both runtimes accept letters, digits, spaces, `_`, `-`, `.`, simple character
classes such as `[A-Za-z]`, and `\d`, `\w` or `\s`. Anchors `^` and `$` are
optional. Only the last atom may repeat with `+` or `*`. Registrations with
unsupported patterns are omitted.
Minimum length and patterns apply only to discovery.

Each target has `id`, `owner`, `title`, `url` and `category`. Optional fields
are `parentId`, `scope`, `breadcrumbs`, localized `aliases`, `description`,
`icon`, `slug`, `subtitle`, `status`, `repository` and `repositoryId`.
The server stamps the owner. Discovery may add an authorized plain-text
`excerpt`, `matchKind` (exact, prefix, fuzzy or content) and a simple
`anchor`. The host builds `deepLink` from the owner's URL plus the anchor.
The owner may declare `anchorParam: "message_id"` to use a query parameter instead of a fragment.
Only save owner and ID. Never persist a discovery source, excerpt or anchor
as the identity. Resolve again before using a saved shortcut.

Use `Syrus::Host::Navigation` in Ruby or `navigationKeys` from
`@syrus/plugin-sdk` in TypeScript. Components are 1–80 ASCII letters,
digits, dots, underscores or hyphens. Scope defaults to `global`. Bind a
concrete parent like `repository.7` into a contextual page or folder.

| Builder | Example ID | Owner declares |
| --- | --- | --- |
| page | `page:library.shelf:repository.7` | `page:library.shelf` |
| folder | `folder:library.books:global:builtin:recent` | `folder:library.books` |
| personal_folder (personalFolder in TS) | `folder:library.books:global:personal:8` | `folder:library.books` |
| repository | `repository:7` | `repository` |
| entity | `entity:library.book:2` | `entity:library.book` |
| slug | `slug:BOOK:2` | `slug:BOOK` |

Plugin namespaces begin with the registering plugin's name and a dot.
A plugin may claim its own enabled registered slug prefix. Ambiguous owners
are withheld. Use the canonical displayed number for slugs. For external
indexed records, use the enabled source registration and
`Navigation.indexed_id(source, row)` to combine the declaring plugin,
`source.search_type` and `row.fetch(source.row_id_key)`. The originating
plugin registers that entity namespace and batch-loads records by those IDs.
When an indexed record already has a registered canonical slug, the adapter
should emit the same slug key as direct lookup instead. Never infer ownership
from indexed URLs, supplied owner fields or result titles. The server groups
hits by enabled owner, calls resolve once per batch and accepts only requested
IDs. An index can disappear without taking saved destinations with it.

## Frontend and lifecycle

Read the signed-in bootstrap's `go_to` manifest through a live getter.
`new NavigationClient(() => bootstrap.go_to, refreshBootstrap)` in
`app/frontend/navigation/client.ts` exposes `search(query, context, publish?)`
and `resolve(ids, context, publish?)`. Both return promises of targets.
Pass `{ category, page, repositoryId, limit, signal }`. Abort on query,
category or page changes. Search requests run independently, one POST per
eligible server provider to `/api/v1/app/navigation/search`. Resolution sends
one independent POST to `/api/v1/app/navigation/resolve` per server owner,
batching that owner's IDs within the overall limit of 40. The client
includes the scope automatically. The optional publisher gets each batch's
source, targets and failure flag. The final result follows registration order
and the total limit for search. Resolution restores input order. Rank and deduplicate by ID before display.

For local providers declare `local: true` in the same server metadata.
Default-export a `NavigationProvider` from
`app/frontend/navigation/<key>.tsx` in the plugin or call
`registerPluginContribution("navigation_provider", pluginName, key, { default: provider })`
in an external bundle. Use the returned disposer on unload. Both methods may
return arrays or promises. Use only already authorized data for that scope,
return your own owner ID and routes, and honor the abort signal. Use a server
provider for sensitive lookups or cross-owner discovery. A local owner also
needs server resolution if an index will discover its records.

The client stores no target cache. Key consumer caches by scope and clear them
on access, plugin or account changes. Call `invalidate()` on those events and
`dispose()` on teardown. A stale scope cancels publication and calls the
refresh callback on server rejection. Contribution changes cancel pending work.
The independent `catalog.ts`, `local.ts`, `ranking.ts` and `visits.ts` modules
expose catalog, provider lookup, ranking and successful visit observer seams.

Existing sidebar, settings, admin and repository pages may add a `navigation`
hash with `aliasKeys`, `descriptionKey`, `icon` and `children`. Each child has
`id`, `labelKey`, `path`, optional `order` and the same enrichment fields.
Emit only visible children. Older pages retain their existing label, icon,
path and order with no additional aliases or children.

For request specs load `spec/support/shared_examples/navigation_provider.rb`,
define `user`, `provider_id`, `owner_id`, `query`, `target_id`, and
`canonical_url`, then include `"a navigation provider"`. Use the normal
registry snapshot harness and add plugin-specific visibility and deletion
examples. The frontend client tests exercise the same contract with local
and delayed providers.

## Core page catalog

`Navigation::Pages` (`core.pages`, category Navigation) is the core provider
for page destinations. It is registered directly in
`config/initializers/plugin_registry.rb`; no plugin registers it and no plugin
registers its own pages a second time.

- `Navigation::CorePages` defines every human-facing core page once: stable
  key (`page:core.<key>:global`), canonical path, area, breadcrumb group, order,
  icon, access (`user` or `admin`) and an optional flag. Titles, descriptions,
  searchable aliases and breadcrumb groups are Rails I18n keys under
  `navigation.pages.*` and `navigation.groups.*` in English, German and Latin.
  Redirects, API paths, single-record templates and create/change actions are
  not destinations. Adding a menu entry or route without a definition fails
  `spec/services/navigation/core_pages_spec.rb`, which reads the SPA menus.
- `Navigation::PluginPages` reads the same `sidebar_pages` and `admin_pages`
  surface contributions the SPA already consumes (`page:core.plugin:<plugin>.<id>`;
  admin-surface pages append `.admin` so a sidebar and an admin page sharing a
  registration id keep distinct identities, and registrations pointing at one
  path, including a path core defines, are one destination). Titles, aliases and
  descriptions come from the registration's `label_key` and `navigation` keys,
  resolved from the plugin's frontend locale files (`Navigation::FrontendText`),
  with the plain `label` as the legacy default. Children come from the validated
  `navigation.children` and are withheld when their label key cannot be resolved. Disabling a plugin withdraws its pages;
  a page's `authorize_path` hook and admin-only status are checked on every
  search and resolve. Plugins contribute top-level pages only. Records such as
  individual reviews, events or memories need their own provider.
- Authorization is decided on the server per request. A destination the user
  hides in their sidebar stays in the catalog, a forbidden one is never returned
  or resolvable. Plugin page titles come from the registration's `label_key`
  resolved from the plugin's frontend locale files, falling back to its
  declared `label`. A plugin-owned destination such as Plugin Services is not
  defined in core: the enabled plugin's registration is its only source, so
  disabling the plugin withdraws it.

The descriptor bootstrap sends (`Pages.navigation_for(user)`) lists only the
namespaces and routes the signed-in user may open; forbidden destinations never
appear in it. The profile destination exists only while some enabled
registration declares the `/profiles/:id` route. Because building it reads every
plugin's page registrations, `Navigation::Pages` has its own metadata allowance
(`Catalog::CORE_METADATA_LIMIT`) outside the plugins' shared budget.

## Smart folder catalog

`Navigation::SmartFolders` (`core.folders`, category Navigation) offers the
built-in and personal smart folders of every subject the user can open, from
any page and whichever sidebar parent is active. It reads the subject
registrations from `SmartFolder` (core subjects plus every registered plugin
subject) and nothing else: a plugin that registers a subject with
`SmartFolder.register_subject!` and a page that lists it needs no navigation
registration of its own.

- Identity is `folder:<subject>:<scope>:builtin:<key>` for a built-in folder
  and `folder:<subject>:<scope>:personal:<record id>` for a personal one. The
  scope is `global` for a subject listed on one page. A subject whose registered
  path takes a `repository_id` (the SDLC pipeline) lists inside a repository
  tab: its folders use `repository.<id>`, are offered only for repositories in
  the caller's accessible set whose `repo_page_tabs` currently contain the
  folder's path, and carry `repositoryId` plus the repository in the breadcrumb.
  A scope that does not fit the subject never resolves. The canonical URL is the
  registered listing path plus `?smart_folder_id=<record id>`, so a plugin's
  subject path must be its real listing route; a client-supplied title, URL or
  owner is ignored.
- A subject is offered only while the page listing it is available to the user:
  a core page the user may open (admin subjects need the admin role) or an
  enabled plugin page whose `authorize_path` hook accepts it. Removing the
  registration or disabling the plugin withdraws its folders. Personal folders
  are visible to their owner only.
- A subject whose canonical pages differ from its payload `path` (a legacy
  prefix API consumers rewrite, or a list both in the admin area and in a
  repository tab, like Agent Insights) registers `navigation_path:` on
  `SmartFolder.register_subject!`. It takes an optional `repository_id` and
  returns the page to open; without one the subject's `path` is used. Each
  destination is offered separately, global and `repository.<id>`.
- Search never runs every tab provider: repository tabs (some count badges)
  are only consulted once a repository-scoped folder's own name can answer the
  query, and then for the current repository, repositories the query names by
  slug, and a few others (`SCOPED_REPOSITORY_LIMIT`). A personal folder whose
  name equals the query survives the `PERSONAL_LIMIT` cap.
- Titles are the localized built-in names (`nav:smart_folder.names.<key>`)
  with the registered name as the default. Equal names stay distinct: each
  folder carries its page as the breadcrumb and as qualified aliases
  ("blocked jobs", "jobs blocked"). The folder's own name must match, so a
  page name alone does not list its folders and no unrelated dashboard answers.
- No counts or dashboard payloads are read. Queries are constant per request.
  Built-in rows are reconciled when a subject has none yet, so a subject is
  navigable before its list is first opened; a warm request writes nothing.
  Search matches personal folders in the database and returns at most
  `PERSONAL_LIMIT`; resolution fetches the requested ids directly, so a saved
  folder is never lost to that cap. Repository-scoped subjects look at the
  current repository, or at most `SCOPED_REPOSITORY_LIMIT` accessible ones.
  The descriptor lists every own folder's route by id so none is rejected as
  unauthorized. Creating, renaming or deleting a personal folder changes the
  provider's access version, so a client holding the old scope is rejected and
  refreshes.
