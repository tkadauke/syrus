# Test quality: merge-train failure evidence

This is the evidence behind the test quality catalog in
[testing conventions](../engineering/conventions/testing.md). It comes from
production grader output and repair-run diffs for merge trains on the Syrus
repository, December 23 to 30, 2026.

## What failed

Most merge-train grading failures were tests that broke when correct changes
met, not code that broke. In that week, 37 merge trains hit 360 test
failures.

| Failure kind | Failures | Trains hit | What broke it |
| --- | --- | --- | --- |
| Exhaustive list or exact count | 53 | 24 | Two members each added an entry; each updated the count for its own |
| Generated or golden file out of date | 40 | 26 | Members changed sources whose generated output was then stale |
| Timeout under load | 27 | 13 | Fixed 5 s and 600 s limits on a contended grader |
| Strict mock or exact call | 25+ | 8+ | Another member added a call or keyword to a mocked collaborator |
| Real interaction | most of the rest | 27 | New validations, renamed values, `nil` from a refactor |

## What the repairs changed

| Repair changed | Repairs |
| --- | --- |
| Only tests | 24 |
| Tests and product code | 21 |
| Only product code | 15 |
| Only generated or hash files | 5 |

In 24 of 65 repairs the product code was already right, and each train still
paid about an hour for a repair and a full regrade. The formal registry
layout spec's exact item count read 229, 234 and 253 within the week.

## Follow-up work

The catalog is the standing convention. These pieces are not done yet:

1. **Shared helpers** the good examples would benefit from: a permissive fake
   GitHub client, factory methods for common valid states (a failed workflow,
   a retryable Job), a query-scaling matcher, and scheduled interleavings for
   `run_concurrent_writers`.
2. **Mechanical checks**, ratcheted so existing offenders are listed and only
   new ones fail: `send(:` and `instance_variable_get` in specs (T6);
   `eq(<integer>)` on `.size`, `.count` or `.length` (T3); strict
   `instance_double` of our own service classes (T2); `timeout:` below 30
   seconds and `sleep` in specs (T9); error expectations with only a regex and
   no class or code (T5).
3. **Rewrite the known offenders** that cost the most trains first: the formal
   registry counts, the text-outcome allowlist counts, the failure-handler and
   polling specs' strict GitHub doubles, the retry-mode exact-argument
   expectations, the pending-action fixtures, the concurrent-writer timeouts
   and the chat pending-action query budget.

Open questions:

- Should architecture specs that find a stale allowlist entry warn instead of
  fail, or should a generator remove the entry?
- Should the mechanical checks be RuboCop cops (editor feedback) or
  architecture specs (grader feedback)?
- Formal mirror hashes are a deliberate review marker. Should a train be
  allowed to refresh them automatically when every conformance spec passes,
  or does that defeat the marker?
