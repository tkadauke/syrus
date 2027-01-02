# Actions provider contract

Actions describe operations. Go to… resolves destinations. Searching, choosing
a target, cancelling and executing an action never activate a navigation target
or record a visit. The shared palette discovers commands from active owners.

## Add an owner

Use a stable ID such as `action_library.loans.renew`. The parts are the
manifest name (reserved `core` for core), provider filename without extension,
and command key. Each starts with an ASCII letter followed by up to 79 letters,
digits, underscores or hyphens. Never derive keys from labels, targets or
order. Keep the same ID across translations and releases. Map the frozen
inventory's three-digit IDs to positive integers in `inventory` (001 becomes
1). List all rows covered by a shared operation. Use separate keys for
variants with distinct behavior. Use an empty array for new commands outside
the inventory. Evidence, demo data and preview switches stay out of modules.

In `plugins/action_library/app/frontend/actions/loans.tsx` default-export
a provider. Core modules live in `app/frontend/actions/providers/*.{ts,tsx}`.
Keep tests alongside them in `*.test.tsx`. External bundles use the same
registry via `registerActions("action_library", "loans", () => import("./loans"))`
from the plugin SDK. Retain the returned disposer for unload. The first
registration of a tuple wins. Duplicate command keys within a provider and
ambiguous Rails owners are withheld. Only enabled plugins load. The host
loads owner locales before requesting commands.

```tsx
import { actionAdapter, type ActionProvider } from "@app/pluginSdk"
import { BookIcon, t, renew, parseDays } from "../loans"

export default {
  source: "server",
  commands: () => [{
    key: "renew", inventory: [], group: t("loans"), label: t("renew"),
    aliases: [t("extend")], icon: BookIcon, target: "explicit",
    flow: "form-confirmation", eligible: () => true,
    prepare: actionAdapter(parseDays, async ({ context, targets, signal }, days) => {
      await renew({ account: context.account, targets, days }, signal)
      return { status: "completed", invalidate: ["loans"] }
    })
  }]
} satisfies ActionProvider
```

The imports stand for owner code. Use the existing locale bundles in English,
German and Latin. Use `source: "browser"` for local operations such as changing
view state. These need no Rails provider. Their optional `lookup(key, query,
context, signal)` returns choices directly. Never decide server access from
browser state. Use `source: "server"` for permission-sensitive commands.

Use optional localized `description` for the row and `consequence` for
the review. A form without `fields` receives a trimmed string. With
`fields`, the adapter receives an object keyed by each field’s `key`.
Supply a localized `label`, optional `type` (text or number) and optionally
`options` with string values and localized labels for a native picker.
Fields are required unless marked `optional`. An explicit picker passes
the chosen target through the invocation. Keep secrets in protected flows.

## Publish context and consume results

The shell supplies the authenticated account, pathname, enabled plugins and
access version. Call `useActionPublisher({ current })` in a detail view,
`useActionPublisher({ focus })` in a focused panel and
`useActionPublisher({ selection })` in a table. Pass the plugin name as the
second argument in plugin views so disabling the plugin also withdraws
its context. Publish only stable
`{ type, id, revision }` strings. Each field uses the most recent publisher
until cleanup. No record payloads, credentials or form values belong here.
A standalone host can use `ActionContext.publish` and its returned disposer.

Create one `ActionClient` per active `useActionContext()` store and dispose
it on cleanup. Supply `stale` to clear visible results, `result` to announce
outcomes and `invalidate` to refresh owner query keys. Search with
`client.search(text, signal)`. It matches all terms against group, label
and aliases. Route changes (including query changes), account changes,
publisher changes, plugin enablement and module registration changes retire
prior work. Abort outstanding reads on dismissal. Discard stale replies even
when the underlying operation cannot be cancelled. A cancelled HTTP request
does not imply a rolled-back write.

- `eligible` returns false for irrelevant or unauthorized commands, a localized
  nonempty reason for a visible temporary block, or true. Server denial wins.
- `global` takes no target. `current` and `focus` require their exact published
  identity. `selection` uses every selected record in order. Never silently
  truncate or substitute. For `explicit`, call `client.lookup(row, text, signal)`
  and pass an actual returned choice to `client.prepare(row, input, choice)`.
  Another lookup invalidates that choice.
- `direct` runs immediately. For `picker` and `form`, obtain owner input first.
  The adapter parses a copy before execution. For `confirmation` and
  `form-confirmation`, show the consequence, values and all prepared targets,
  then call `execute(true)` only on approval. Other flows use `execute()`.
  Back or cancel discards the preparation. `protected` supplies only
  `handoff(request)` to open the dedicated owner workflow. Collect secrets,
  approvals and irreversible decisions there. Never accept a method, tool
  name or endpoint from a result.
- Successful handlers return `completed`, `handoff` or `cancelled` and optional
  localized message and invalidation keys. Handle thrown errors in the owner.
  The client consumes the preparation even on failure. Search afresh to retry.

## Rails reads and writes

Declare `provides action_provider: "ActionLibrary::Loans"` in the manifest.
Core classes under `app/services/actions/providers/*.rb` register on prepare.
See the [executable provider](../../../../spec/fixtures/actions/library.rb).
Set `KEY = "loans"`. Both POST endpoints under `/api/v1/app/actions/` take
`provider`, numeric `account`, `route`, optional `current` and `focus`, and
`selection`. These are hints. Authorize from `context.user` on every read.

- `discover` calls `.discover(context)` for a hash of command keys to true or
  localized disabled reasons. Omit inaccessible records and commands.
- `lookup` also takes `command` and `query`. It checks visibility again before
  calling `.lookup(key, query, context)`. Scope before searching and limit in
  the database. Return symbol-keyed identities with a plain text `label`.
  Readers must be safe to interrupt and observe `context.cancelled?`.
- Responses carry `rows` and `failed`. A stale account or unavailable owner
  returns 409. The host compares role, locale, team and repository access
  and enabled plugins before and after the read. For owner-specific grants,
  implement `.access_version(user)` with a stable revision that changes when
  access changes. A changed scope discards the entire result and returns 409.
  The client allows four concurrent reads, 1.5 seconds per
  provider and three seconds per search. Rails budgets 400 ms per read.
  Queries allow 256 characters, selections and result batches 40 items.
  Split larger provider definitions by responsibility.

Only the fixed owner endpoint writes. Use the current authenticated actor,
a server-defined command, scoped relation, policy and state predicate, and
a non-repeating version such as lock_version. For example,

```ruby
Syrus::Host::Actions.with_targets!(
  provider: ActionLibrary::Loans, command: "action_library.loans.renew",
  account: params[:account], type: "book",
  targets: params.expect(targets: [ [ :type, :id, :revision ] ]).map(&:to_h),
  scope: ->(user) { LoanPolicy.scope(user) },
  eligible: ->(user, book) { LoanPolicy.new(user, book).renew? && book.on_loan? },
  revision: ->(book) { book.lock_version.to_s }
) { |user, books| Renew.call!(user, books, days) }
```

The guard reloads the actor, checks the enabled owner, locks in ID order,
checks every revision and predicate, and requires each mutation to advance
its version or destroy the record. Map `Syrus::Host::Actions::Stale` to a
conflict and refresh. Use transactional writes and defer external effects
until commit. For creates and non-versioned operations use the owner's
durable idempotency contract. Never retry an ambiguous write automatically.

## Test independently

Use [actionHarness](../../../../app/frontend/actions/testing.ts) with a
provider, call `search()`, prepare and execute the returned row and dispose in
test cleanup. The synthetic library and [request examples](../../../../spec/requests/api/v1/app/actions_spec.rb)
run without installed product plugins. Run `npx vitest run app/frontend/actions`
and `bundle exec rspec spec/requests/api/v1/app/actions_spec.rb`. Add local
tests for policy scope, state transitions, localized reasons, stale bulk
members and retries at the owning endpoint.
