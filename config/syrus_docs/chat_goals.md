# Chat goals

Chat goals are chat-scoped continuation loops. A non-terminal goal
records the operator's objective, optional completion condition, mode snapshot,
approval/submission policy, loop iteration count, and durable safeguards for
repeated no-op or blocked iterations.

## Slash commands

`/goal <objective>` starts or replaces the active goal objective for the chat.
`/goal edit <objective>` edits the active goal. `/goal pause`, `/goal resume`,
and `/goal stop` call the same backend goal lifecycle used by the app API, not a
prompt sent to the model. Starting a new goal or resuming a paused goal queues a continuation turn
when the chat is idle. Editing an already-active goal does not
queue another continuation.

The backend also intercepts raw `/goal ...` messages, so UI and API callers
get the same first-class goal command behavior.

## Continuation loop

Goal wakeups are deduplicated and dispatched only while the chat is idle; goal
continuation never starts a second chat turn while another is in flight.

Goal continuations are triggered at goal start/resume, after each productive
goal turn that ends normally while the goal remains active, at goal-linked
proposal confirmation, goal-linked Job implementation/approval/close
boundaries, and goal-linked Epic completion or blocked archival. They appear in the chat as
compact system control messages (for example "Goal continuation started.")
rather than operator-authored messages; the full agent instruction is kept out of
the visible transcript.
Completion, pause, stop, valid blocking, confirmation-required boundaries, and
provider failures do not create an additional goal iteration. Provider retry
recovery re-runs the original turn; a successful recovered turn then resumes
the ordinary continuation loop. Queued operator messages retain their existing
ordering ahead of a continuation that becomes ready while the chat is busy.
Each internal prompt includes the active goal, completion condition, mode
snapshot, policy fields, iteration number, recent provenance-linked
proposals/Jobs/Epics, and the triggering scoped event.

## Agent tools

Chat agents get two goal-evaluation tools:

- `mark_goal_completed(reason, details?)` marks the active goal `completed`.
- `mark_goal_blocked(reason, details?)` marks the active goal `blocked`.

Successful completion and blocked results include the goal id, previous and
new statuses, reason, structured details, and owning chat id, title, and path.
Their chat cards use that metadata to link the goal back to its conversation
and to show the recorded reason and details. Older transcript results without
the additional metadata remain readable.

Agents cannot pause, resume, stop, or cancel goals through MCP. Those state
changes remain operator/API actions unless a later explicit auto policy adds a
separate trusted path.

## Safeguards

Syrus records no-op goal continuation turns when a continuation finishes
without a substantive assistant response, tool activity, or created/updated
provenance-linked goal work.
After repeated consecutive no-op iterations, the goal is marked blocked
and a system audit message is written to the chat. Repeated blocked wake events
are similarly counted by signature and block the goal after
repeated blocked events.

Each completed goal-turn boundary is recorded as a deduplicated scoped event.
Its payload and structured log entry include the goal id, iteration,
termination category, continue/stop decision, dedupe key, progress signature,
and current no-op and blocked-event counters.
