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
