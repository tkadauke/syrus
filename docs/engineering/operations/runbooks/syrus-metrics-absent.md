---
autonomous-investigation: false
---

# Missing invariant metrics

Prometheus has seen no `syrus_invariant_violations` series for 15 minutes.
A healthy sample includes zero counts when all checks pass. Missing data
leaves both invariant alerts unable to detect violations.

**Read only.** Do not change scrape credentials or restart workers.

1. Check the Syrus target's last scrape, error and `up` value in Prometheus.
   A missing target suggests a discovery problem. For a failed scrape, check
   reachability and authentication without copying secrets into the report.
2. If the target is up, compare the authenticated `/metrics` response with
   Prometheus. If only Prometheus lacks the series, inspect metric relabeling.
3. If Syrus lacks the series, check that the running version exports them.
   Check the last completion of `sample_global_metrics` using the
   [recurring job runbook](syrus-recurring-job-stale.md). After five minutes
   without a fresh sample, Syrus stops reporting invariant counts.

Report the last good sample, affected targets and the first point where
the series disappeared.
