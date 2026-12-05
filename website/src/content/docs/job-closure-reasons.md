---
title: Job closure reasons
description: Understand why a Syrus Job closed and who closed it.
---

Syrus records a registered reason whenever a Job closes. The Job page shows
the reason together with the actor, how the close happened, any related Job,
pull request, or Epic, and an explanatory note when one is required.

Reasons distinguish delivered work, replacement by other work, declined work,
exhausted retries, external closure, and internal bookkeeping. This keeps
success metrics meaningful and makes `cancelled` mean only a human close where
no more specific reason was supplied. Reopening a Job clears its current
closure reason without deleting its transition history.

When a Job is closed without delivering its work (cancelled, replaced by
other work, declined, or given up), Syrus also closes its open pull request
with a short comment and deletes its Syrus branch, unless other open work
still depends on that branch. Pull requests Syrus did not open are left alone.
Reopening such a Job starts it over on a fresh branch: its next run opens a
new pull request, and the closed one keeps its history and closing comment.
