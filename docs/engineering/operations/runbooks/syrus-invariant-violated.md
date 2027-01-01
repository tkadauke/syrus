---
autonomous-investigation: true
---

# Open invariant violation

A positive `syrus_invariant_violations` means the periodic monitor recorded
an open episode where Syrus broke a rule about its state. Record the
`invariant` and alert `severity`. A critical alert can also fire when
`syrus_invariant_violation_oldest_age_seconds` exceeds two hours, even
if the underlying episode is a warning. Check both gauges at the alert
time, taking the maximum across replicas for each invariant and episode
severity.

**Read only.** No writes, retries, restarts or deploys. Leave pauses and
locks in place.

1. Use `GET /api/v1/admin/invariants?only=<invariant>&include_resolved=true`.
   Check both episode severities and inspect the subject, `affected_ids`, `details`,
   `first_detected_at` and `last_detected_at`. This evaluates the rule live.
   If the violation is absent, check for evaluation errors and a matching
   recently resolved episode before concluding it cleared.
2. For `slot_holders` or `paused_rebase_holds`, inspect the affected
   `GET /api/v1/admin/jobs/:id` and `GET /api/v1/admin/workflows/:id`.
   Compare pause time, running steps and the reported slot owner. Paused work
   has held scarce rebase slots. A separate possibility is a paused rebase
   blocking a merge train on the same branches even after releasing its slot.
3. For `unowned_chat_busy_flags` or `overdue_chat_wakeups`, match the chat
   across both checks without a Job filter. A busy flag left behind by a
   turn that never claimed the chat can cause repeated wakeup retries.
   Check `GET /api/v1/admin/queue/pending` for repeated `ChatWakeupFireJob`
   arguments using the [queue runbook](syrus-control-plane-queue-stale.md).

Report the rule, affected subjects, duration, evidence of blocked work and
any difference between the sampled alert and live results.
