# UI Component Contracts

`@app/components/ui` is the stable public import surface for shared Syrus frontend primitives. It exposes the DOC-27 semantic layer alongside compatibility exports for existing shared components so core routes and plugins can migrate without visual churn.

## Current Exports

| Component                                  | Contract                                                                                                                                                                                                                                                                                                                                         | DOC-27 migration target                                                                                                                 |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------- |
| `Button` / `buttonClasses`                 | Native `<button>` with variants `primary`, `secondary`, `danger`, and `success`; sizes `sm`, `md`, and `icon`. Defaults to `type="button"` and keeps `buttonClasses` for links or other non-button elements that need matching styling.                                                                                                          | Remains the command primitive; future semantic wrappers should compose it rather than duplicate button class strings.                   |
| `Input`                                    | Native `<input>` with `invalid` and `fullWidth`; `fullWidth` defaults to `true`.                                                                                                                                                                                                                                                                 | Remains the control primitive used by future `Form.Field` contracts.                                                                    |
| `Select`                                   | Native `<select>` with `invalid` and `fullWidth`; `fullWidth` defaults to `true`.                                                                                                                                                                                                                                                                | Remains the control primitive used by future `Form.Field` contracts.                                                                    |
| `Textarea`                                 | Native `<textarea>` with `invalid` and `fullWidth`; `fullWidth` defaults to `true`.                                                                                                                                                                                                                                                              | Multiline control primitive used by `Form.Textarea`.                                                                                    |
| `Checkbox`                                 | Native checkbox input; optional `label` wraps the input in a label for implicit association.                                                                                                                                                                                                                                                     | Remains the boolean-control primitive.                                                                                                  |
| `Toggle`                                   | Native `<button role="switch">` with controlled `checked` and `onChange`; optional `label`.                                                                                                                                                                                                                                                      | Remains the switch primitive.                                                                                                           |
| `Form`                                     | Compound field primitives: `Field`, `Label`, `HelpText`, `ErrorText`, `Actions`, plus typed `Input`, `Select`, `Textarea`, `Checkbox`, and `Toggle` wrappers that inherit field IDs, disabled state, invalid state, and descriptions.                                                                                                            | Use for settings, setup, modal, and plugin forms instead of local field helpers.                                                        |
| `Modal`                                    | Portal dialog with backdrop click, Escape handling, focus trap, focus restore, accessible `label`/`labelledBy`, and overrideable panel/backdrop classes.                                                                                                                                                                                         | Remains the dialog primitive; future modal shells should compose it.                                                                    |
| `Card` / `Skeleton`                        | Framed repeated item/preview primitives; `Card` supports `base` and `preview` variants plus `compact`.                                                                                                                                                                                                                                           | `Card` stays for repeated cards/previews. Broader panels should migrate to future `Surface`/`Section` primitives.                       |
| `StatusPill` / `TonePill`                  | `StatusPill` maps state strings to translated labels and state tones; `TonePill` renders the shared tone pill. `PILL_TONE_CLASSES` remains available for composite/link pills.                                                                                                                                                                   | Likely wraps or aliases a future lower-level `Pill`, preserving the state mapping contract.                                             |
| `PanelMessage`                             | Simple notice surface with `muted`, `error`, `success`, and `warning` tones.                                                                                                                                                                                                                                                                     | Migration bridge to a future `Notice` primitive. Existing tone names must keep working.                                                 |
| `PageHeading` / `SectionHeading`           | Route and section heading scale. `PageHeading` renders `<h1>`; `SectionHeading` renders `<h2>` by default and accepts `as`.                                                                                                                                                                                                                      | Migration bridge to future `Page.Title` and `Section.Title` primitives.                                                                 |
| `Surface`                                  | Low-level framed area with `panel`, `raised`, `subtle`, `inset`, `danger`, `warning`, and `success` variants plus density padding.                                                                                                                                                                                                               | Use when `Section` is too opinionated but a tokenized shell is still needed.                                                            |
| `Text`                                     | Polymorphic text element with body, muted, caption, label, mono, and heading variants plus semantic tone classes.                                                                                                                                                                                                                                | Use for routine typography instead of call-site raw text color classes.                                                                 |
| `Stack` / `Inline` / `Cluster` / `Toolbar` | Small layout helpers for vertical rhythm, inline metadata rows, wrapping clusters, and command rows.                                                                                                                                                                                                                                             | Use for common spacing/alignment without repeating layout class piles.                                                                  |
| `Page`                                     | Compound page shell: `Page.Root`, `Header`, `Nav`, `HeadingGroup`, `Title`, `Description`, and `Actions`. `Root`'s `gutter` prop is shared via context (`usePageGutter`, `usePageGutterRestoreClassName`) so `Header` and `Nav` auto-restore the mobile inset under `gutter="responsive"` instead of every consumer hand-writing `px-4 sm:px-0`. | Owns route layout, page title copy, description, and actions.                                                                           |
| `Section`                                  | Compound content section: `Section.Root`, `Header`, `Title`, `Description`, `Actions`, and `Body`.                                                                                                                                                                                                                                               | Owns operational panels and major route content bands.                                                                                  |
| `LinkText`                                 | Tokenized React Router or anchor link text.                                                                                                                                                                                                                                                                                                      | Use for inline/navigation links instead of repeating brand hover classes.                                                               |
| `Notice`                                   | Tokenized alert/callout surface with `info`, `warning`, `danger`, `success`, and `neutral` tones plus optional actions.                                                                                                                                                                                                                          | Replaces ad hoc warning/error/success panels and backs `PanelMessage`.                                                                  |
| `Pill` / `Badge`                           | Tokenized rounded chips for state, tags, and compact labels.                                                                                                                                                                                                                                                                                     | `TonePill` remains the domain status bridge; new generic chips should use these.                                                        |
| `DataTable`                                | Compound table primitive: `DataTable.Root`, `Header`, `Body`, `Row`, `HeadCell`, `Cell`, and `Empty` with responsive overflow.                                                                                                                                                                                                                   | Use for dense operational tables, sortable headers, checkbox columns, interactive rows, row group headers, and consistent empty states. |
| `DescriptionList`                          | Compound metadata primitive: `DescriptionList.Root` and `DescriptionList.Item`.                                                                                                                                                                                                                                                                  | Use for settings, diagnostics, repository metadata, and job summary panels instead of hand-rolled `<dl>` grids.                         |
| `CodeSurface`                              | Tokenized code/log surface with `command` and `multiline` modes, built-in copy button or custom `copySlot`, and overflow-safe `<pre><code>` rendering.                                                                                                                                                                                           | Use for commands, transcripts, logs, tool output, and compact code snippets instead of local `<pre>` class piles.                       |
| `Metric` / `Stat`                          | Compound dashboard summary primitives: `Group` and `Card` with responsive columns, label/value/meta slots, and semantic value tones.                                                                                                                                                                                                             | Use for admin/job/workflow summary counters and health cards.                                                                           |
| `Timeline` / `ActivityRow`                 | Ordered event-list primitives for workflow, run, and job activity rows with tone markers, timestamp/meta slots, details, and actions.                                                                                                                                                                                                            | Use for dense operational history surfaces.                                                                                             |
| `ToolCard`                                 | Shared result-card shell for core and plugin tool renderers: `Root`, `Header`, `Body`, and `Footer` with semantic accent tones.                                                                                                                                                                                                                  | Use as the common card shell under chat tool-card renderers and plugin-defined cards.                                                   |

## Import Policy

New app and plugin code should import these primitives from `@app/components/ui`:

```tsx
import { Button, Input, Page, Section, StatusPill, Text } from "@app/components/ui"
```

DOC-27 primitives are intentionally boring React passthroughs:

```tsx
<Page.Root size="wide">
  <Page.Header>
    <Page.HeadingGroup>
      <Page.Title>Dashboard</Page.Title>
      <Page.Description>Queue and work state</Page.Description>
    </Page.HeadingGroup>
    <Page.Actions>
      <Button>New Job</Button>
    </Page.Actions>
  </Page.Header>

  <Section.Root divided>
    <Section.Header>
      <Section.Title>Work attempts</Section.Title>
    </Section.Header>
    <Section.Body padding="sm">
      <Text muted>No attempts yet.</Text>
    </Section.Body>
  </Section.Root>
</Page.Root>
```

Forms should use the compound field API so labels, help text, errors, disabled state, and `aria-describedby` stay consistent:

```tsx
<Form.Field controlId="repository-name" error={errors.name}>
  <Form.Label required>Repository name</Form.Label>
  <Form.Input value={name} onChange={onNameChange} />
  <Form.HelpText>Use the GitHub repository name, without the owner.</Form.HelpText>
  <Form.ErrorText />
</Form.Field>
```

Existing imports from `@app/components/Button` or nearby relative paths remain supported while pages migrate incrementally. Do not redesign callers as part of an import-only migration.

## Inventory Notes

The initial audit found the listed primitives used across core routes such as dashboard, job detail, repository settings, admin pages, chat panels, and design-system preview, plus plugins such as scheduled tasks, design docs, build cache, test insights, git history, and agent activity. That spread makes a stable barrel import useful immediately, while the current component implementations preserve the existing visual behavior.

Component gallery work can live in the `syrus_dev` plugin later.

## Job and Epic status

Use `resolveJobStatus(record)` or `resolveEpicStatus(record)` from
`@app/lib/workStatus`. Both return a stable `key`, a `common` namespace
`labelKey`, a semantic `tone`, an `icon`, a `motion` and a separate
`attention` flag. Use these only for Jobs and Epics. Workflow, Run and
tool results retain their own semantics.

```tsx
import { resolveJobStatus } from "@app/lib/workStatus"
import { WorkStatusAttention, WorkStatusPill, WorkStatusStripe } from "@app/components/WorkStatus"

const status = resolveJobStatus(job)
return (
  <div className="relative bg-surface ps-4">
    <WorkStatusStripe status={status} />
    <WorkStatusPill status={status} striped />
    <WorkStatusAttention status={status} />
  </div>
)
```

Pass `striped` to a pill or standalone icon beside a stripe so only the
stripe pulses on landing. Without a stripe the arrow moves. Use `compact`
for a badge and `count={n}` for a count. Provide an adjacent localized
label for the decorative `WorkStatusIcon` and `WorkStatusDot`. Keep
attention or stuck indicators separate from the lifecycle.

### Wire data and precedence

Job detail, compact Jobs, dependency targets, Epic detail and preview
records and their children add `work_status`. For example, a closed Job
can have `{ "state": "closed", "effective_state": "merged", "outcome": "merged" }`.
The lifecycle `state` and existing summary fields remain available to
other consumers. `outcome` is null for open Jobs, otherwise `merged`,
`success`, `gave_up` or `neutral`. A done Epic has outcome `success`.
Open Jobs can carry a normalized `blocker` and `active_work` (repairing,
landing or running). Never send raw blocker details through this field.

Use `App::WorkStatus.job(job, workflow: workflow)` with already loaded
evidence, or `App::WorkStatus.classify(state, reason)` for grouped counts.
For a collection, pass visible records to `App::WorkStatus.jobs_by_id(records)`.
It reads one ownership snapshot for blockers and shared activity. Supply
`workflows:` keyed by Job ID when the records lack latest workflow columns.
Only aggregate records visible to the viewer. Registry success takes
precedence over category. A successful non-merge is completed or needs
no change. Approval alone says nothing about delivery.

The resolvers also adapt partial cached records. Supply `state`,
`summary_state`, `closure_reason` and available blocking or activity
fields from `JobStatusInput`. Only the server can classify plugin outcomes
reliably. Restricted records expose no detail. Closure wins over stale
activity, then current failures and blocks win over repair, landing,
running and base state. An active repair can supersede a prior failed
lifecycle. Epic done and archived win over the landing flag.

Use `<WorkStatusProgress counts={preview.work_status_counts ?? {}} total={preview.epic.jobs_count} />`
with counts by effective stage across all visible children, including
those outside the preview limit. The unaccounted remainder is pending.
Pass `restricted` to hide the entire breakdown. Focus, hover or tap the
bar for all labeled counts. See the Design System gallery for both
landing treatments and live theme examples.
