---
autonomous-investigation: false
---

# Stale recurring job

`syrus_recurring_job_last_success_seconds` measures elapsed seconds since
the last observed successful completion. A person must compare that age
with the task's schedule and usual runtime. A long interval may be normal,
so this alert does not start an investigation Job.

**Read only.** No writes, retries, restarts or deploys. Do not trigger the
task manually or change its schedule.

1. Match the metric's task key to `key` in
   `GET /api/v1/admin/queue/recurring`. Record `class_name`, `schedule`,
   `last_run_at` and `last_finished_at`. The metric tracks completions by
   class, so tasks sharing a class can share a success timestamp. A recent
   scheduled occurrence alone does not prove success.
2. If several tasks missed scheduled occurrences, inspect scheduler and
   worker heartbeats in `GET /api/v1/admin/queue/workers`. If scheduling
   continued, look for the class in `GET /api/v1/admin/queue/pending` and
   `GET /api/v1/admin/queue/active`. Compare ready and claim times to
   distinguish a backlog from a long execution.
3. Check `GET /api/v1/admin/queue/failed?since=<ISO8601>` from the last
   known success for repeated errors. If control-plane work is waiting,
   check for a wakeup retry storm using the
   [queue runbook](syrus-control-plane-queue-stale.md).

Report the expected cadence, last observed completion, affected classes
and where execution appears to have stopped.
