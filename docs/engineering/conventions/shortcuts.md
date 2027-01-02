# Keyboard shortcuts

Import from `@app/shortcuts` in core or the host plugin SDK in a plugin.
The signed-in shell already supplies `ActionScope` and `ShortcutsProvider`.
Keep the pointer control and route both paths through the same handler.
Remove any old window listener when switching an action to this API.

## Migrate a binding

The three-argument `useShortcut("o", openBook, { description, group })`
and `useOptionalShortcut` continue to work. The object form adds an ID
that stays fixed across locale changes and an explicit scope.

```tsx
const open = {
  id: "library.books.open",
  surface: t("library:title"),
  label: t("library:open"),
  aliases: [t("library:read")],
  icon: BookIcon,
  group: t("library:navigation"),
  groupOrder: 1,
  order: 2,
  scope: "widget",
  defaultCombo: "o"
} satisfies ShortcutDefinition

useShortcut({ ...open, root: readerRef, target: book, eligible: command.eligible,
  available: !busy, run: openBook })
const { title, "aria-keyshortcuts": keys } = useShortcutHint(open)
return <button type="button" title={title} aria-keyshortcuts={keys} onClick={openBook}>
  {open.label} <ShortcutKeycap item={open} incidental />
</button>
```

Supply localized strings and aliases for all supported locales. Give plugin
bindings their owning `plugin` name. A focused `root` contains the active
element. Omit it for a page-wide or shell-wide binding. Publish the revisioned
target through `useActionPublisher`. A supplied `target` must match the
Actions focus or, without focus, current entity including its revision.
Only literal `true` from `eligible` enables a binding. Use the existing Actions
UI for forms, confirmations and protected handoffs. The shortcut registry
never prepares or executes a command. Use `useShortcutBindings(array)` to
replace a dynamic set together. Unmount releases all claims.

A `ShortcutLayer` isolates a dialog. Within a layer the order is dialog,
widget, collection, panel, route, global. Give nested widgets a root and
explicitly register every key they own. Keep an unavailable claim mounted
with `available: false` to block a less specific action. Opt out of dispatch
on embedded surfaces with `data-shortcuts="off"`. Only movement may set
`movement: true` for repeat. Use `allowWhileTyping` only for an intentional
field shortcut. Use actual symbols, `space`, `mod+enter`, or physical
`ctrl+shift+digit1`. Reserve G, >, ?, C, Shift+C, Shift+J and Shift+E for the
shell. Test metadata with `assertShortcutCatalog` and exercise actual keys
using the fixture in `app/frontend/shortcuts/testing.ts`.

## Help and unmounted surfaces

Use `ShortcutLayer displayShortcutsFromParent` around help. Read
`useParentShortcuts()` for local definitions at the invoker, `useGlobalShortcuts()`
for shell definitions and `useShortcutCatalog()` for permitted examples.
`useActiveShortcuts()` retains legacy registrations during migration.
Only the displayed parent stays live under help. The dialog owns dispatch.

Export a default `ShortcutCatalog` function from
`app/frontend/shortcuts/catalog/<surface>.ts` or
`plugins/<plugin>/app/frontend/shortcuts/<surface>.tsx`. No barrel edit is
needed. The loader imports enabled plugins and their translations on demand.
An external plugin can call `registerShortcutCatalog(plugin, key, loader)`
and invoke the returned disposer on removal.

Use a unique ID across catalogs. Within a surface and scope, each normalized
key combination must also be unique. If independent providers collide, All
omits both conflicting rows and keeps unrelated rows in either load order.

```ts
const books: ShortcutCatalog = context =>
  canReadLibrary(context) ? [{ ...openDefinition(), contextual: true }] : []
export default books
```

Build definitions with the current translations on each call. Reuse the
surface permission predicate and omit restricted labels when access is
unknown. Keep catalog modules independent of route components. Use generic
contextual examples for dynamic shortcuts and omit record-specific positions.

## Focus and presentation

- Pass the final permitted tab array, current ID, `ready`, translated
  `describe`, `previous`, `next` metadata and existing router `select` callback
  to `useVisibleTabs`. Render the returned `{ tab, key }` pairs. Set `ready`
  false for stale or loading data. Overflow still participates in cycling.
- Give `useShortcutCollection` an ordered ID array, root ref, four movement
  descriptions and only the supported operations from `collectionKeys`.
  Each can override `combo`. Spread `rowProps(id)` onto a focusable row,
  preserving its focus outline. Supply `reveal(id)` for virtual rows and
  pass a route-owned `memory` ref for back navigation. Moving focus or pressing
  the pointer outside the list cancels pending row restoration. Use `focus(id)` after
  closing a preview. Render `ShortcutSelectionStatus` with a localized
  selection message and `ShortcutHintStrip items={list.hints}` where space
  permits. Pointer use hides the strip.
- Register focusable region refs with `useShortcutRegion` and call the
  function from `useRegionCycle()` with 1 or -1. Publish safe references
  with `useCopyTarget(value, root)` and menu openers with
  `useContextualMenu(value, root)`. Omit the root for a page fallback.
  `useShortcutFocus()` reads both from the nearest owner.
- Pass account settings as `preferences` on `ShortcutsProvider`. Single
  characters and hints default on. Supply existing opt-outs in `disabledIds`
  and the preferences component in `preferencesView`. Render
  `<ShortcutPreferencesSlot onBack={returnToGuide} />` inside help.
  Incidental hints respect preferences. Guide keycaps remain visible.
