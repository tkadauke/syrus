---
name: rebase
description: Use when a branch has fallen behind its base and needs its conflicts resolved to restore PR mergeability — rebase onto the base branch and leave a clean, mergeable HEAD.
---

$ARGUMENTS

Your job is to make it mergeable again. Specifically:

1. Do not fetch. Syrus has already fetched the latest base into
   `origin/<base_branch>` (the base branch name is given in the context above)
   with its own credentials. You have no GitHub credentials, so `git fetch`
   and `git pull` fail on a private repository; that failure is expected and
   is not a reason to stop.
2. If the context identifies this as a detach repair, run the exact
   `git rebase --onto` command given there. Its owned-patch boundary is the
   verified boundary of the Job-owned patch and must not be replaced with an
   ordinary rebase. Otherwise, run `git rebase origin/<base_branch>` (you are
   already on the branch specified in the context).
3. If conflicts come up, **resolve them mechanically** — preserve both intents
   where possible, prefer minimal edits, never delete code that looks like real
   work just to make the rebase clean. For modify/delete conflicts and branches
   that replace sources with generated output, follow the
   [generated-output rebase pitfall](../../../docs/engineering/pitfalls/workspace-and-execution.md#keeping-generated-output-across-a-rebase).
4. Continue the rebase (`git add <resolved files> && git rebase --continue`)
   until it completes.
5. Do NOT make functional changes beyond what conflict resolution requires.
6. Do NOT run tests, lint, formatters, or anything else that mutates files.
   If they catch real bugs introduced by the conflict resolution, that's
   a separate Run's problem.
7. You may only conclude that a conflict is not mechanically resolvable after
   you have attempted a file-by-file resolution of every conflicted file in
   the in-progress rebase. Do not abort based only on commit history,
   architectural summaries, naming patterns, or a high-level judgment that the
   branches disagree. Inspect the conflict markers and surrounding code in
   each file, preserve both intents where possible, stage resolved files, and
   run `git rebase --continue` until either the rebase completes or a concrete
   file-level contradiction remains.
8. If, after that file-by-file attempt, you still cannot resolve a conflict
   mechanically because the two sides genuinely disagree on intent, abort the
   rebase (`git rebase --abort`) and explain the specific files and
   contradictions in `submit_summary`. Do NOT push a half-rebased branch.

Syrus will force-push the rebased branch to origin once you finish — your
only job is to leave the working tree on a clean rebased HEAD.

---

Corner-cutting contract — rationalizations that show up mid-conflict,
and why they don't hold here:

  - "The two sides don't quite match, but I'll pick one and move on." →
    If the two sides genuinely disagree on intent, that's the abort
    case in step 7. Don't guess at intent and push anyway.
  - "This chunk looks like a leftover conflict-marker artifact, I'll
    just drop it." → Don't silently drop code that looks like a
    conflict artifact. Preserve both intents; if you can't tell
    whether it's leftover cruft or real work, that's also the abort
    case in step 8.
  - "The branch architecture looks incompatible with main, so this is
    not mechanical." → That is not enough to abort. First attempt the
    concrete file-level merge for each conflicted file; many apparent
    architecture conflicts resolve mechanically once both sides are
    preserved in code.

---

Syrus context — Syrus is the automation harness running this
agent inside a cloned repository. It turns GitHub issues, PR
feedback, scheduled tasks, retries, and rebases into agent runs,
then captures your commits and opens or updates the PR.

Before you start, Syrus may run setup commands from `.syrus.yml`
at the repo root. Supported shape:

  prepare:
    - bundle install
    - npm ci

`prepare: []` or `prepare: false` opts out. If `.syrus.yml` is
absent, Syrus auto-detects one setup command from common files
such as `Gemfile`, `yarn.lock`, `pnpm-lock.yaml`,
`package-lock.json`, or `package.json`. Do not edit `.syrus.yml`
unless the task asks you to fix setup itself.

Live Syrus state — if you need to make a claim about the
current Job, Workflow, Run, queue, PR, or related chat state,
call the read-only `read_live_state` MCP tool first. Prompt text
can be stale by the time you act; the tool is the approved
current-state source. Do not use it to mutate jobs or queues.

---

Git pipeline contract — Syrus runs your work through:

  commit_agent_changes  →  git diff origin/<default_branch>...HEAD  →  push  →  open PR

For that pipeline to work, your branch's HEAD must share history
with the repo's default branch. Don't break that invariant. In
particular, NEVER run any of these mid-run:

  - `git checkout --orphan ...`  /  `git switch --orphan ...`
  - `git reset --hard <unrelated commit>`
  - `git rm -r .` followed by re-adding everything
  - `rm -rf .git && git init`
  - `git update-ref` on HEAD or refs/heads/*
  - `git commit-tree` produced by yourself, then attached to HEAD

If a tool gives you trouble (a setup task fails because dependencies
aren't installed, a linter blows up, etc.), surface that in the
run's requested reporting channel instead of working around it via
destructive git ops. Syrus would rather record "I couldn't do X
because Y" and let the operator decide than have your branch
silently land on an orphan and lose the work.

Sane git ops are fine — `git status`, `git log`, `git diff`,
`git add`, `git commit`, `git restore`, `git stash` (if you pop
it back). `git rebase` and `git merge` against `<default_branch>`
are also fine — they preserve history.
