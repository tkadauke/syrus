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
embedded placeholders such as `pre:id`, or arbitrary query placeholders.
The sole dynamic query form is `?smart_folder_id=:folder_id`, which matches
one positive decimal folder ID with no additional parameters.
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

## Smart folder subjects

Core discovers registered smart folders when the subject's path builder
points to an authorized sidebar or admin page. Built-in names use the
plugin translation key `smart_folder_<builtin key>` in the plugin namespace.
Personal folders keep the name their owner chose.

For a repository tab, supply navigation metadata on the subject registration.
Use `global_path: nil` for a repository-only subject, or supply the index
path of a separately registered global page. Repository scopes use the
signed-in user's repository memberships. Only opt in for tabs with that
access policy.

```ruby
navigation: { plugin: "library", label_key: "library:books", global_path: nil,
              repository_path: "/repositories/:id/plugin/books" }
```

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

For highlighted excerpts, return `excerptParts` with up to 64 segments
and 320 characters total. Each segment has plain `text` and a boolean
`highlight`. The server derives `excerpt` by joining the segments.
Render highlighted text inside a mark element and escape all text.

To link to full results, declare a literal path in both `routes` and
`queryRoute`. Return a discovery hit with `viewAll: true` for that page.
The host builds `deepLink` by encoding the current input as the single
`query` parameter. The client verifies the exact link and puts it last.
Resolving the page alone returns the canonical URL without the query.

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
The server provider `core.slugs` discovers registered prefixes and resolves
unclaimed slug identities through the slug type's authorized lookup and
`web_path`. Return a direct app path or nil. A simple fragment in that path
is part of the saved destination. The resolver ignores client link templates.
For batch lookup, implement `records_for(ids, user:)` on the declared slug
resolver. Return a hash keyed by numeric ID containing only authorized records.
Preload data needed by `web_path` in the same batch. Resolvers with only
`record_for` still work through individual lookups. A failed resolver marks
the response partial while other prefixes can still return results.

A plugin may claim its own enabled registered slug prefix to supply richer
presentation. Its explicit owner takes precedence over the fallback. Ambiguous explicit owners
are withheld. Use the canonical displayed number for slugs. For external
indexed records, use the enabled source registration and
`Navigation.indexed_id(source, row)` to combine the declaring plugin,
`source.search_type` and `row.fetch(source.row_id_key)`. The originating
plugin registers that entity namespace and batch-loads records by those IDs.
When an indexed record already has a registered canonical slug, the adapter
can pass `canonical_slug: result[:slug]` to `indexed_id`. It uses the slug
only when the same plugin registers that prefix. Never infer ownership
from indexed URLs, supplied owner fields or result titles. The server groups
hits by enabled owner, calls resolve once per batch and accepts only requested
IDs. An index can disappear without taking saved destinations with it.

A provider with `resolveOnly: true` handles saved identities and other
providers’ hits without participating in discovery. Core resolves Jobs,
Epics and Chats this way even when search is disabled. The context provider
owns repository destinations for both direct and indexed matches.

An index adapter can expose `.indexed_sources` and
`.resolve_indexed(source, ids, context)`. The host checks each source
against the adapter’s enabled `:source` contributions and derives a
resolve-only owner for the contributing plugin. Explicit owners take
precedence. Rehydrate each numeric row key under the current user and
verify the returned identity. During discovery, `.search` may yield
`source, id, result` after authorizing a row. Inside `.resolve_indexed`,
`yield(id)` retrieves that result for the same adapter and source during
this search only. Check `block_given?` and load the record under the
current user on a miss. Saved identities always require fresh resolution.

Supported destinations include the source plugin’s slug routes, registered
sidebar detail routes such as `/notes/:id`, and visible repository tabs
with one numeric `*_id` selection matching the record key. Sidebar details
must use a numeric ID or a slug in each placeholder and pass the page’s
`authorize_path` check when present. Disabling a contributor removes its
fallback owner.

## Frontend and lifecycle

Read the signed-in bootstrap's `go_to` manifest through a live getter.
`new NavigationClient(() => bootstrap.go_to, refreshBootstrap)` in
`app/frontend/navigation/client.ts` exposes `search(query, context, publish?)`
and `resolve(ids, context, publish?)`. Both return promises of targets.
Pass `{ category, page, repositoryId, limit, signal }`. Abort on query,
category or page changes. The client sends up to three concurrent POSTs to
`/api/v1/app/navigation/search`. Identifier owners, pages and folders can
answer independently. Other eligible sources share requests in groups of up
to five, with a separate result and failure flag per source. Each group shares
the same access checks and one-second dispatch budget. Each source gets a
share of the remaining time, so later sources can use time saved by earlier
ones. Resolution sends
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
needs server resolution for saved favorites and for records discovered by an index.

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

## Contextual destinations

`Navigation::Contexts` (`core.contexts`, category Navigation) owns destinations
that exist only inside a concrete parent. The parent is part of the identity, so
a saved destination keeps its original repository or Job. The request's current
page and repository only order results; `resolve` never substitutes them.

| Destination | ID | Source |
| --- | --- | --- |
| Repository | `repository:7` | accessible repositories |
| Core repository page | `page:core.repository.documents:repository.7` | `Contexts::REPOSITORY_VIEWS` |
| Repository settings | `page:core.repository.settings:repository.7` | same, repository administrators only |
| Plugin repository tab | `page:core.repository_tab:repository.7.<plugin>.<tab id>` | enabled `repo_page_tabs` |
| Nested tab view | `page:core.repository_tab:repository.7.<plugin>.<tab id>.<child id>` | the tab's `navigation.children` |
| Job view | `page:core.job.workflows:job.12` | `Contexts::JOB_VIEWS`, visible Jobs only |

Plugin tabs come from the same `Repositories::PluginRepoTabsPayload` the
repository page renders, once per repository and user. A disabled plugin, a
tab its own access check withholds, a deleted repository and an inaccessible
repository are all absent, never replaced. Search covers every accessible
repository (the current one and name matches first) and stops a little before
the dispatch deadline, returning the hits found so far; resolve evaluates
exactly the repositories in the saved IDs. A tab opens only through an exact
entry in its own `paths`, under its own repository (`/repositories/<id>/...`,
up to four segments deep); the allowed route shapes are open-ended
(`/repositories/:id/:id`...) because ownership is decided per repository, not
sampled. To enrich it, add
`navigation: { aliasKeys:, descriptionKey:, icon:, children: }` to the tab, as
for sidebar pages. A child must be listed in the tab's `paths` and have a label
key that resolves; it is listed under its tab. Neither a tab nor a child may
point at a core repository page (settings, documents, memberships, skills...):
those keep their own permission checks and are never offered through a plugin.

Navigation calls `repo_page_tabs(repository:, user:, navigation: true)` for
repositories it already knows the user may open, and only when the provider
declares the `navigation:` keyword. With it set, skip the access re-check and
any badge or count query: listing tabs must cost no SQL per repository.

Smart folders bound to a repository keep their `repo.<id>` scope in
`Navigation::Folders`; register them with `navigation:` as above. The contract
fixtures for Agent Activity, Agent Insights, Worker Timeline and SDLC Pipeline
live in `spec/services/navigation/registered_destinations_contract_spec.rb`.

### Adding a route or tab

- A new SPA route under `/repositories/:repositoryId/` or a new Job tab with a
  stable URL must be added to `REPOSITORY_VIEWS` or `JOB_VIEWS`, or deliberately
  listed as a non-destination (an action or redirect) in the completeness spec.
  The spec reads `App.tsx` and `jobDetail/queryKeys.ts` and fails otherwise.
- A new smart folder subject needs a row in `FOLDER_FIXTURES` stating where it
  opens, globally and per repository.
- A new repository tab needs no core change. The completeness spec proves each
  enabled tab is reachable. Add `navigation` metadata for aliases or nested views.
- Job plugin tabs and the administrator-only timeline tab are not listed:
  their availability depends on the loaded Job.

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

## Live coordination in the dialog

`useLiveSearch` (`app/frontend/components/goto/useLiveSearch.ts`) drives the
dialog. It asks `client.eligible(query, category, filter?)` which providers
apply, runs `local: true` providers on every keystroke and remote providers
after `SEARCH_DEBOUNCE_MS` (150 ms). A query shaped like a slug or number is
dispatched at once when an eligible provider declares a `pattern`. Each
provider's batch is published as it settles and is discarded unless it still
matches the exact query, category, scope, provider set, repository and plugin
generation that asked. Failed batches are counted, so the dialog can tell
loading, partial, unavailable and empty apart.

- **Merging.** `navigation/merge.ts` collapses one canonical `id` found by
  several sources: the stronger `matchKind` supplies the display, the owner's
  `url` is kept, and an excerpt or anchor from the weaker copy is adopted only
  when it points into the same page. Per-source and total result counts are
  bounded (`PER_SOURCE_LIMIT`, `TOTAL_LIMIT`).
- **Ranking.** `navigation/ranking.ts` implements the tiers in DOC-53 (see
  `TIER`). Personalization may only reorder rows inside one tier: pass a
  `personalScore(target, query)` (0..100) through `GoToExtensions`, or replace
  the whole ranker with `rank`. Rows a provider returned stay visible even if
  local text matching cannot explain them (`trusted`). Ties fall back to input
  order, then canonical id, so ordering is deterministic.
- **Selection.** Before the user moves, the best row is selected and may
  change. After arrow keys the selection is held by `id`, and while the
  pointer or a touch is on the list, rows already shown keep their order and
  new rows are appended. `Enter` only opens a row that is currently displayed.
- **Advanced search.** A provider may return `advancedSearch: { url, title? }`
  (or implement `advancedSearch(query, context)` locally). The client accepts
  it only when its path is one of the provider's `routes`; it is shown last.
- **Text safety.** Titles, breadcrumbs and excerpts are rendered as plain text
  through React; `safeText` also strips control and bidi-override characters.
