---
autonomous-investigation: false
---

# Approved work waiting without landings

`syrus_landing_queue_depth` shows approved or landing Jobs waiting while
`syrus_jobs_landed_total` has no increase over the alert window. A person
must judge whether the delay fits the current merge train's grading time
or an intentional pause. This alert does not start an investigation Job.

**Read only.** No writes, retries, restarts or deploys. Do not resume work,
override checks or merge branches.

1. Compare depth by `blocked_reason` across the alert window. Use the maximum
   per reason across replicas. `none` indicates eligible work. Check for
   gaps in the landing counter before treating a flat graph as a stall.
2. Use `GET /api/v1/admin/invariants?only=landing_progress,slot_holders,paused_rebase_holds`.
   Follow affected IDs to `GET /api/v1/admin/jobs/:id`. Check whether
   paused work holds a scarce slot or a paused rebase blocks only its stack.
3. Use `GET /api/v1/admin/activity` and `GET /api/v1/admin/workflows/:id`
   to compare recent step completions with the start of the delay. A merge
   train regrading a changed commit can make progress without landing any
   member until all required checks pass.
4. If unrelated repositories stopped together, check
   `GET /api/v1/admin/queue/pending` for delayed control-plane checks and
   follow the [queue runbook](syrus-control-plane-queue-stale.md).

Report the last progress time, affected repositories, current blockers
and whether grading is advancing.
