# Review workspace

The Review workspace is a focused list of Jobs on which the signed-in operator can make an approval decision now. Enable the bundled **Review Workspace** plugin to add **Review** to the primary sidebar. Its badge is the number of currently actionable Jobs. When the Jobs dashboard is available, it also shows an optional notice with the actionable count and a link into Review; the Review route and sidebar entry remain available independently of the dashboard.

On the mobile Jobs list, the review count links directly to Review beside the folder control. When several notices are available, use the notice carousel below the controls to reach Review.

A Job appears when it is visible and writable by the operator, is an ordinary non-investigation Job in the implemented state, and can accept that operator's approval. Active workflows, Runs, WorkUnits, rebases, visual review activity, and pull-request check status do not remove an implemented Job from Review Workspace. Jobs with unresolved dependencies remain reviewable but sort after otherwise equivalent unblocked Jobs. Explicit priority, the time the Job became ready, and its numeric ID complete the deterministic ordering.

Selecting **Review** opens a full-screen, distraction-free workspace with the eligible Job rail, the canonical Job review evidence and source-diff experience, and approval and feedback actions. Visual evidence, diff versions, annotations, and plugin-contributed review content are the same content shown on Job detail. Jobs without screenshots show the canonical no-evidence state instead of a placeholder artifact.

The workspace stores no inbox, read/unread, or durable deferred state. Defer only removes a Job for the current workspace session. A deep link selects a Job only while it remains eligible; otherwise the workspace safely selects the first current item or shows its caught-up state. The eligible stack supplies one revision-consistent approval snapshot, so independently loading review evidence cannot leave a Ready Job with a stale disabled action. Approval and feedback use the normal Job lifecycle endpoints and recheck authorization and the current PR state. Successful actions remove the item and advance the stack.

On desktop, press **A** to approve for landing immediately, **F** to open feedback, or **D** to defer the current Job for this session. Press **?** to see the available shortcuts.

On mobile, one Job is presented at a time. Swipe vertically on the Job to move through the stack, swipe right to open (but not complete) approval confirmation, swipe left to defer for the session, or long-press for details. The mobile card shows a compact decision brief built only from signals present on the Job (readiness, change scope, checks, review findings, test plan, visual evidence count, Epic), never inferring risk or change type, plus links to the Job, its Epic, its PR (opens GitHub in a new tab), and the full diff. A dismissible first-use gesture coach appears once; reopen it from the Job details sheet. Gestures beginning at the browser edge do not claim rightward navigation. Keyboard shortcuts are also available. J/K selects Jobs, left/right navigates visual evidence, A starts approval, F opens feedback, and Escape exits. Reduced-motion preferences disable gesture transforms. Exiting returns to the previous application view.

Pinch a screenshot above the decision brief to zoom in. Drag with one finger to pan, or use the dots to switch screenshots. Pinch back to 1× or tap **Reset zoom**. At 1×, swipe between screenshots or tap one to open Job details.

Disabling the plugin removes its routes, sidebar entry, badge, and frontend contribution without changing Jobs or approval records.
