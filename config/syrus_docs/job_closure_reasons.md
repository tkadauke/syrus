# Job closure reasons

Every closed Job has a registered `closure_reason`. Reasons are grouped as
delivered, replaced, declined, gave up, external, bookkeeping, or cancelled.
The registry also declares whether a reason counts as success and whether it
requires a Job, PR, or Epic reference or an explanatory note.

Agents close Jobs with `close_job`; they must choose a registered reason and
provide every required reference and note. Declined outcomes require operator
confirmation. Human UI and CLI closes may omit a reason; Syrus records those
as `cancelled` with human provenance. System automation always supplies a
registered reason.

The Job page shows the current reason, actor, route, references, and note.
Reopening clears the current reason while the `StateTransition` history keeps
the prior closure audit record.
