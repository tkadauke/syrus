---
autonomous-investigation: true
---

# Stale control-plane queue

`syrus_global_queue_oldest_age_seconds{queue="control_plane"}` exceeded the
alert threshold. The oldest ready job is still waiting for a worker to
claim it. Admission and landing checks can fall behind even while workers
are busy.

**Read only.** No writes, retries, restarts or deploys. Do not purge jobs
or clear chat flags.

1. Check `syrus_global_queue_sample_age_seconds` for a stale sample.
   In `GET /api/v1/admin/queue/pending`, find rows with `queue_name` equal to
   `control_plane`. Compare the oldest `ready_at` with the alert time. Check
   pagination before treating the visible rows as the whole backlog.
2. Compare `GET /api/v1/admin/queue/workers` with
   `GET /api/v1/admin/queue/active`. Look for stale workers, old claims,
   or fresh claims dominated by one class. Check
   `GET /api/v1/admin/queue/failed` for corresponding errors.
3. If `ChatWakeupFireJob` dominates, compare wakeup IDs in the argument
   previews. A busy chat can repeatedly defer the same wakeup. Overlapping
   retries have crowded other work out of this queue. Use
   `GET /api/v1/admin/invariants?only=unowned_chat_busy_flags,overdue_chat_wakeups`
   to match the wakeup ID and chat. An overdue wakeup alone can also be a
   consequence of queue starvation.

Report the oldest wait, delayed classes, worker health and evidence for
or against a retry storm. Omit raw arguments from the report.
