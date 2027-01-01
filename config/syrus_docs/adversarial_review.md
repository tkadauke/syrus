# Adversarial Review

Adversarial review adds an independent critic agent to the implementation loop. Before graders run, a separate agent reads the original issue and the implementation diff, then judges whether the changes address the requirements correctly and flags any problems it finds.

## How it works

When adversarial review is enabled (rounds > 0), Syrus inserts a bounded, review-first loop before the grader step chain. Most workflows that have this loop (`initial`, `retry`, `pr_comment`, `chat_feedback`, `external_pr_feedback`) lead with a bare top-level `implement`/`respond` step — implementation or feedback-response happens regardless of whether adversarial review or a grade loop are configured — so the loop itself always starts with the reviewer, never a redundant repeat of that work. `coding_handoff` has no such leading step (a chat coding session already produced the diff before the workflow started), so its reviewer falls back to a fresh `git diff` against the default branch instead, and `coding_handoff_fix` plays the repair role — see [Coding handoff workflow](#coding-handoff-workflow) below.

```
adversarial_review(1)
  approved         → exits the loop, findings carry forward but no repair needed
  needs_work       → implement/respond (repair), then, if rounds allow another
                      review after it, adversarial_review(2) → repeat the same decision
```

- **A `needs_work` verdict always gets a repair reaction** — the corresponding
  `implement`/`respond` step is inserted regardless of remaining review budget,
  including when `rounds: 1`.
- **The repair pairs with another review whenever budget remains** — iteration N's repair is followed by review N+1 as long as N was not the last round `rounds` allows.
- **Once the review that just ran was the last one `rounds` allows**, its `needs_work` repair runs alone, with no trailing review — there's no budget left to act on further feedback, so the loop exits straight to grading once that last repair finishes.

A reviewer that cannot perform the review submits `declined` instead of a verdict. A declined review counts as a review that did not execute: Syrus retries it once on another provider that the review's provider routing names, if one is usable, and a second decline ends the review as unavailable (skipped with a warning, or failed when the review is required). It never becomes a repair request.

`rounds: N` means exactly N review opinions get sought; every one of them — including the last — gets exactly one repair reaction. The loop never ends on an unreacted-to `needs_work`, and it never fails the workflow on its own (unlike the grader retry loop, which genuinely can exhaust its budget and fail).

When the final repair changes HEAD, Syrus marks the previous review evidence
stale and records a pending workflow warning that the repaired HEAD was not
re-reviewed because the budget was exhausted. The warning remains available
for operator judgment while the workflow continues to later review gates,
graders, and PR creation; the stale verdict is never presented as approval of
the repaired HEAD.

Worked out for `rounds: 1, 2, 3` (worst case: every review says `needs_work`):

| rounds | materialized sequence |
| --- | --- |
| 1 | `review(1)` → `implement` → stop |
| 2 | `review(1)` → `implement` → `review(2)` → `implement` → stop |
| 3 | `review(1)` → `implement` → `review(2)` → `implement` → `review(3)` → `implement` → stop |

Each `adversarial_review` call: a fresh agent (in a new session) reads the issue and the diff from the last `implement`/`respond` step, then calls `submit_adversarial_review` with a verdict and findings. Any workspace changes the reviewer makes are discarded — the reviewer is read-only.

After the loop exits (by approval or by exhausting the budget), the grader chain runs on the final committed state. In `initial`, `retry`, `pr_comment`, and `chat_feedback` that grader chain is itself check-first — see [`workflow_steps.md`](workflow_steps.md) — so it doesn't re-run `implement`/`respond` again before grading; it only adds a repair step back in if a grader iteration actually fails. `external_pr_feedback`'s grader chain is check-first too, for the same reason, even though it has no `.syrus.yml`-driven format/generate config to apply.

## Verdicts

The reviewer agent must call the available `submit_adversarial_review` MCP tool name with one of two verdicts:

- **`approved`** — the implementation is acceptable. The loop records the findings and continues to the next step (or exits the loop if rounds are exhausted).
- **`needs_work`** — the implementation has problems. Findings are stored and fed back to the `implement` agent on the next iteration.

If the agent does not call the required `submit_adversarial_review` tool, the step fails with "agent didn't call submit_adversarial_review".

Each new reviewer Run also owns immutable, SHA-bound review evidence. Syrus
freezes the reviewed base, head, canonical diff digest, routed provider/model,
and review-policy versions before invoking the reviewer. When routing pins no
model, the reviewer runs the provider account's default model, and the
evidence records the model the provider reported for the session once, after
the reviewer runs. Submission succeeds
only while the workspace still matches that snapshot. Changed source marks the
evidence stale permanently, rejects the verdict, and forces repair/rereview to
produce fresh evidence. Findings artifacts remain authoritative; their
`review_evidence_id` is a provenance link, and legacy entries without one are
shown with a `legacy` evidence marker rather than receiving fabricated backfill
values. Bound entries expose their evidence state; an approval whose evidence
later becomes stale is presented as stale rather than as a current approval.

## Findings carry-forward

Findings accumulate across review iterations and appear in the workflow detail UI.

- The reviewer gets all prior findings so later rounds know what was already flagged.
- The repair agent gets the `needs_work` findings it must address.

### Review panels

Provider-routing rules may select a serial review panel. At execution time the
review step expands into one provider-pinned member step per available member
and a collect step. The collector applies the configured unanimous, majority,
or `at_least` consensus and appends the aggregate verdict last, so the normal
review gate continues to read the final entry. Member entries include
`provider`, `model`, and `panel_id`; minority findings from an approving panel
are retained as non-blocking notes rather than required repair feedback.
Unavailable members follow the rule's `drop`, `hold`, or `fail` policy and its
minimum-member requirement. Rules that resolve to zero or one effective member
retain the ordinary single-review behavior. Permanent provider refusals found
during execution use the same unavailable-member policy and are not retried.
An authorized override can make an exact-commit negative or unavailable member
non-blocking without replacing its original verdict or evidence.

## Configuration

### Instance-wide (AppSetting)

Set **Adversarial review rounds** in application settings. The range is 0–10
and the default is 0 (disabled).

`rounds: 1` seeks exactly one review opinion. If that review comes back `needs_work`, it still gets a repair reaction — the reviewer's feedback is always addressed by a repair `implement`/`respond`, it just doesn't get reviewed a second time since the budget is exhausted after one opinion. Set `rounds: 2` or higher to have the repair reviewed again before grading.

### Per-repo and per-project (.syrus.yml)

```yaml
adversarial_review:
  rounds: 2
  required: false
  criteria:
    - Verify all new endpoints enforce authentication
    - Check that database queries use parameterized inputs
    - Confirm error messages do not leak internal state
```

Per-repo configuration overrides the instance-wide setting. Set `rounds: 0` to disable for a specific repo even when the instance default is non-zero.

`required` defaults to `false`. When the reviewer cannot execute at all
(provider context limit, repeated missing required tool call, or another
execution-unavailable path), Syrus records the review as `skipped`, raises a
WorkflowWarning, and continues. Set `required: true` to fail the workflow
instead. This policy only covers "could not execute"; a reviewer that runs and
returns `needs_work` still follows the normal repair loop.

### criteria

`criteria` is an optional array of strings under the `adversarial_review` key. Each entry is a reviewer focus area — security patterns, API contracts, coding standards, or any concern the operator wants the reviewer to check.

Root `.syrus.yml` criteria are repo-wide by declaration scope. In a root-only repository, this preserves the legacy behavior: every adversarial review receives the root criteria. In a monorepo, nested `.syrus.yml` files can also declare `adversarial_review.criteria`; those project criteria are added only when the diff under review touches that project's directory. The reviewer prompt includes affected project metadata and the union of relevant root and project criteria.

Identical criteria are included only once in the prompt. These criteria supplement (not replace) the standard review checklist: the reviewer still checks for bugs, regressions, missing edge cases, and maintainability issues on top of any operator-provided criteria.

`criteria` is optional. Omitting it keeps existing behaviour. An empty array is valid. Blank entries are silently dropped.

## Session continuity

The adversarial reviewer resumes its session from the previous `adversarial_review` step in the same loop, so it has context from prior review iterations. It does not share a session with the `implement` agent — the separation is intentional to avoid anchoring bias.

## Which workflows include adversarial review

Adversarial review runs in `initial`, `retry`, `pr_comment`, `chat_feedback`, `external_pr_feedback`, and `coding_handoff` workflows when rounds > 0. It does not run in `ci_failure`, `auto_merge`, or maintenance workflows (`rebase`, `stack_rebase`).

### Retry workflow

`retry` has the same shape as `initial`: a bare top-level `implement` step, then, when enabled, the review-first adversarial review loop before visual review and the grader retry chain:

```
implement → adversarial_review(1) → [implement → adversarial_review(2) → ...] → visual_review? → graders
```

### Feedback workflows (pr_comment, chat_feedback, external_pr_feedback)

These workflows lead with a bare top-level `respond` step, the same way `initial`/`retry` lead with `implement`. When adversarial review is enabled, the loop runs before the grader retry chain, review-first:

```
respond → adversarial_review(1) → [respond → adversarial_review(2) → ...] → graders
```

The reviewer prompt includes:
- A note that this is a feedback workflow (not a fresh implementation)
- The full feedback history (PR comments or chat message) being addressed

The reviewer reads the `respond` step diff rather than an `implement` step diff, and has visibility into what feedback the agent was asked to handle.

### Coding handoff workflow

`coding_handoff` validates work a Coding Mode chat session already committed, before opening a PR. It has no bare leading `implement`/`respond` step to review — `coding_handoff_fix` plays the "agent_step" role instead, the same shape `implement`/`respond` play elsewhere:

```
adversarial_review(1) → [coding_handoff_fix → adversarial_review(2) → ...] → visual_review? → graders
```

When the chain has no implementation or response step, review uses the current
diff against the default branch. A `needs_work` verdict is repaired by the
coding-handoff repair step, which also handles grader failures.
