# Achievements

The `achievements` plugin owns achievement definitions, canonical unlocks, and
per-user acknowledgments. It is disabled by default, experimental, and can be
toggled in **Admin → Plugins**. The bundled registry contains exactly the
sixteen founding Syrus Honors.

## Definitions

Each definition has a stable `key` (lowercase dotted snake_case), a positive
integer `version`, and:

| Field | Meaning |
|---|---|
| `scope` | `instance` (a milestone unlocked once per installation) or `user` (an accomplishment attributed to one user) |
| `trigger` / `evaluator` | Identities of the domain event and evaluator class that will award it |
| `subject_kinds` | What the unlock may point at: `job`, `epic`, `repository`, `workflow`, `user`, `installation` |
| `visibility` | `visible` or `hidden` |
| `category`, `rarity` | Grouping category and the presentation metal: `bronze`, `silver`, `gold`, or `imperial` |
| `presentation` | Fixture metadata only: `title_key`, `description_key`, `inscription_key`, `glyph`, `teaser_key` (strings up to 200 characters) |

The registry validates the whole set: duplicate keys, unknown vocabulary,
empty or duplicate subject kinds, `instance` scope with a `user` subject,
`user` scope with an `installation` subject, unknown or oversized presentation
values, and a `teaser_key` on a hidden definition. Problems are logged at boot
and never stop the instance; code that must refuse to proceed uses
`Achievements::Registry#validate!`.

## Unlocks and acknowledgments

An unlock is unique per definition and owner (`instance`, or `user:<id>`), so
repeated delivery of the same event is idempotent and keeps the first unlock's
evidence. The subject (a Job or Epic) is recorded for linking, but does not
change uniqueness. Evidence is bounded primitive JSON: string-keyed hashes,
arrays, strings, numbers, booleans and nulls, nested at most three levels,
strings up to 500 characters, 4 KiB total.

Acknowledgment is per user and unique per unlock, including for instance
unlocks; acknowledging never changes the unlock. Only the attributed user can
acknowledge a user unlock.

## Disabling, retention, and purge

- **Disable** keeps all rows. Cleanup below still runs while disabled.
- Destroying a **user** removes the unlocks attributed to them and the
  acknowledgments they recorded. Instance unlocks remain.
- A **Job or Epic** subject is a weak reference: destroying it keeps the unlock
  and its evidence, and readers must tolerate a subject that no longer resolves.
- Unlocks are history and are never aged out.
- **Purge** (`bin/rails 'plugin:purge[achievements]'`) drops all
  `achievements_*` tables. The plugin holds no data outside the database, and
  adds no columns or callbacks to core tables.

## Evaluation

The plugin subscribes to the public Job, Epic, plugin-enablement, and scheduled-
task domain events it needs and never
adds callbacks to core models. Each event is matched to the definitions whose
`trigger` names it and handed to the definition's evaluator. Delivery is
at-least-once and unordered, so evaluation only ever calls the idempotent unlock
write: repeated or reordered events cannot duplicate an unlock, and the first
unlock's timestamp and evidence are kept.

Invalid definitions are logged and skipped; a transient failure such as a database error is handed to a plugin-owned background job that retries with backoff, so the event is not lost (core never retries failed domain-event subscribers itself).

**Attribution.** An instance milestone is never credited to a person. A per-user
accomplishment is credited only for work an operator started themselves: a
`direct` Job created by core, an Epic created by an operator, feedback they
authored, an explicit retry or reopen they requested, an approval they gave, or
a recurring task they created. Scheduled identities, incidental owners and
viewers, agents, coworkers, closers, and mergers earn nothing for a user. When
nobody can be credited, a per-user definition is not awarded. Plugin-owned
observations make multi-event counters replay-safe and stop growing at their
threshold; disabling pauses observation and re-enabling resumes the retained
progress without scanning old rows.

## Founding honors

Instance honors record the first observed Job, the exact 100th, 1,000th, and
10,000th Jobs, the 100th observed Epic, successful landings in all 24 local
hours, the first successful scheduled Job and non-PR delivery, the first
third-party plugin enabled, and a successfully completed Epic of at least ten
Jobs with no failed Workflow. Personal honors cover a user's first initiated
Job to land, authored feedback whose follow-up lands, an authored ten-Job Epic,
an explicit recovery of failed work, 100 approvals whose Jobs later land, and
100 successful Jobs from recurring tasks they created.

## Acknowledgments and reveals

Everyone sees every instance unlock; a user sees only their own user unlocks.
Another user's unlock behaves as if it does not exist. The API (all under
`/api/v1/app`) returns definition metadata and unlock and acknowledgment
timestamps, never evidence or subject references:

| Route | Effect |
|---|---|
| `GET /achievements` | Visible unlocks with this user's acknowledgment state |
| `GET /achievements/pending` | Visible live unlocks this user has not acknowledged; historical unlocks only after this user replayed them |
| `GET /achievements/pending?subject_type=job&subject_id=<id>` | Pending reveals about one Job or Epic; empty unless the user can access it |
| `POST /achievements/:id/acknowledge` | Acknowledge one unlock |
| `POST /achievements/:id/replay` | Make one reveal pending again for this user (also for a historical Honor) |
| `POST /achievements/reset_acknowledgments` | Clear this user's acknowledgments |
| `POST /admin/achievements/reset_acknowledgments` | Admin only: clear everyone's; requires `confirm=reset_all_acknowledgments` |

`GET /achievements` also lists locked definitions. A locked hidden definition
is reduced to its scope; nothing else about it is exposed. An unlock carries an
`evidence_link` (`kind`, `id`, `slug`) only when its subject is a Job or Epic the
caller can access, so an instance achievement never discloses a private record.

## Honors, Annals, and reveals

Personal Honors appear on each member's profile. Only unlocked Honors belonging
to that profile are shown; acknowledgment and replay controls appear only on the
viewer's own profile. Instance Honors appear in the Annals on **About this
Syrus** (`/instance`), including the existing locked and hidden treatments.
`/achievements` redirects to the viewer's profile for old bookmarks, and the
profile links onward to the Annals. On the Job detail page
the plugin contributes a reveal host only while the user has an unacknowledged
reveal about that Job. Reveals appear oldest first, one at a time, and are
acknowledged only after being presented (visible tab). If saving fails, a retry
button is offered and the reveal stays pending. Reveals honor
`prefers-reduced-motion`, trap focus in an accessible dialog, and play no sound.
Badges use the Syrus Honors medallion system: stable glyph metadata selects one
of sixteen struck-metal emblems, while rarity selects bronze, silver, gold, or
imperial treatment. Localized inscriptions appear with achievement names and
descriptions. Locked badges add a non-color lock treatment; hidden badges omit
their emblem metadata and artwork entirely. Full-motion reveals stage the
medallion, title, inscription, and seal in sequence, while reduced motion shows
the completed composition immediately.

Replay and reset change per-user reveal state only. They never delete or recreate an
unlock or alter its `unlocked_at` or evidence. While the plugin is disabled the
routes are not served and events are not evaluated.

## Silent historical recognition

The first time the founding catalog becomes active on an installation, Syrus
silently recognizes every Honor that retained records can prove. This happens
once per catalog version: on enabling the plugin, and at the first boot after
upgrading an installation that already had it enabled. Ordinary disable and
re-enable never reruns it, a future catalog version gets its own pass, and an
interrupted pass resumes where it stopped without duplicating anything.

- Recognized Honors are normal unlocks. Instance Honors appear in the Annals
  and personal Honors on the right member's profile immediately.
- They are **silent**: each is marked `award_source: "historical"` and is never
  a pending reveal, globally or for a Job, for existing or later-created users.
  Nothing is queued, mounted, or animated, and no acknowledgments are created
  for anyone. Honors earned by qualifying events after activation still arrive
  as normal pending reveals.
- `unlocked_at` is the original qualifying time when it can be established
  (a Job's creation or closing time, an Epic's completion); `materialized_at`
  records when Syrus recognized it. Where only the fact is retained (the first
  third-party plugin), the recognition time is used and the evidence says so.
- Threshold Honors use the exact qualifying record: Job 100, 1,000 and 10,000,
  the hundredth Epic, the landing that completes the 24th hour, the hundredth
  credited landing or recurring success. Composite counters are seeded from
  history, so live progress continues rather than restarting.
- Personal Honors keep the live attribution rules and are awarded only when the
  retained records prove the exact person: the operator who started a direct
  Job, created an Epic, was the sole approver, created a recurring task, or is
  recorded on a reopen transition. Ownership, viewing, closing, agents,
  coworkers, and scheduled identities never earn credit. When provenance was not
  retained (the author of feedback behind Caveat Inventum, the requester of a
  retry) the unlock is skipped, and the skip is logged as
  `reconciliation_skip` with a reason and kept on the reconciliation marker.
- An existing live unlock is never replaced: the first writer wins.
- The explicit **Replay** action works on a historical Honor and makes the
  reveal pending for the requesting user only. Viewing a profile or the Annals
  never does. Historical Honors respect user deletion, plugin disablement, and
  purge exactly like other unlocks, and their evidence links still require
  access to the Job or Epic.

An empty installation receives nothing.

## Development workbench

The plugin contributes an admin page, **Achievements Workbench**
(`/admin/achievements_workbench`), only while both Achievements and Syrus Dev
are effectively enabled. Disabling either one removes the navigation entry and
makes `GET /api/v1/app/admin/achievements/workbench` return `404`; reveals,
the collection page, and evaluation are unaffected. It is admin only. Syrus Dev
contains nothing about achievements: the page, its API, its discussion flow, and
its tests all live in this plugin.

The workbench lists every registered definition with
filters for scope, category, rarity, trigger, visibility, and implementation
status. An implementation status is `implemented` when the trigger has an event
adapter and the evaluator class exists, `partial` when only one of those is true,
and `planned` otherwise. Fixtures are synthetic and never touch real unlocks;
each definition gets locked, unlocked, acknowledged, and reset states. They are
drawn by the production badge (`AchievementBadge`), collection cards, and reveal
(`AchievementRevealContent`, `AchievementRevealQueue`), not a copy of them.
Controls cover replaying the animation phases, a stack of reveals, phone, tablet
and desktop widths, system, reduced, or full motion, and an opt-in sound toggle
that is disabled until reveals have sound. The whole view (filters, definition,
state, viewport, motion, audio) is in the URL for sharing.
Below the badge sizes, card, and reveal, expand **All emblem variants** to
compare every glyph in every metal, scope, and badge state. The catalog starts
collapsed and stays out of preview screenshots even when open.

**Discuss with an agent** captures a screenshot of the preview (which can be
annotated; if capture fails the discussion still starts, noting that no
screenshot is attached), your prompt, and a structured context block with the
definition, fixture state, viewport, motion and audio settings, and a deep link,
then opens a new chat.

### Reviewing badge designs and animation variants

Honors design review works through the workbench:

1. Add or edit definitions in `Achievements::Catalog` with their `presentation` copy keys in the
   `achievements.json` locale files for English, German, and Latin.
2. Change artwork and animation only inside `AchievementBadge` and
   `AchievementRevealContent`/`revealMotionClasses`; the `data-rarity`,
   `data-category`, `data-scope`, and `data-state` attributes are the hooks for
   variants. Do not draw a second badge in the workbench.
3. Review each definition in every fixture state, at phone, tablet and desktop
   widths, with reduced motion on (the reveal must still convey the unlock
   without movement) and off, using **Replay animation** and the start/end phase
   buttons. Check a stacked reveal and a synthetic hidden fixture's locked
   state, which must reveal nothing.
4. If sound is added, export the player from `workbench/soundSupport.ts` so the
   sound toggle and discussion payload pick it up.
5. Use **Discuss with an agent** on each definition to record the reviewed
   state; the deep link reproduces it exactly.
