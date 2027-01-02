# Epic actions

On an Epic detail page, Actions targets the open Epic. Elsewhere, choose an
eligible Epic by title or identifier and check the repository shown beside it.
If the Epic changes while you decide, reopen Actions and review it again.
**New epic** opens the creation form. **Copy identifier**, **Copy epic link**
and **Compare history** only require visibility. To compare the title and
description before and after an edit, choose the edit in **Compare history**.

## Planning and ownership

Changes require write access to an active repository. **Edit epic** and
**Add job** open the corresponding forms. **Claim epic** is available for
unclaimed backlog or ready Epics. Only the claimant or an administrator can
release a claim. Administrators can reassign the Epic and its Jobs to another
writer. Review the scope of **Set auto-approval** before saving a rule for
child Jobs.

Use **Add dependency** with the prerequisite Epic's identifier. Only manual
dependencies can be removed. **Remove dependency** and **Change state** show
your choice for confirmation before applying it. **Move to backlog** applies
to ready Epics. Confirm **Archive epic** carefully because archiving closes
unfinished child Jobs.

## Starting work

**Start epic** requires a ready Epic that is unclaimed or claimed by you,
with at least one child Job and none still in triage. Product owners cannot
start Epics. On the Epics dashboard, switch to list view and check the Epics
you want to start. **Start selected epics** requires every selected Epic to
qualify. Confirm the full selection together. If a target changed, refresh
and select again. Child Jobs still wait for their dependency gates.

## Reversals and branch repairs

With unlanding enabled, writers can use **Plan reversal** on a completed
Epic whose children all landed successfully with recorded commits. An active
or successful rollback of the Epic or any child blocks another reversal.
The preview makes no changes. Before confirming **Unland epic**, review the
affected Jobs, commits, files, dependents, deployment warnings and graders.
Confirmation creates a rollback Job and preserves the original landing.

Only administrators can **Restack epic** on an unfinished, unarchived Epic.
Check the proposed branch order, base changes and skipped Jobs, enter a
reason and confirm the repair. A changed plan requires a fresh review.
