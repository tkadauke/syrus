---
title: Syrus CLI
description: Install, authenticate, chat, review, and manage Syrus work from the terminal.
---

# Syrus CLI

The Syrus CLI is a standalone Go binary under `cli/`. It talks to the
same app and admin JSON APIs as the React UI, but keeps the common
operator loop close to the checkout: chat with Syrus, review inbox items,
open PRs, check out Job branches, and print test plans.

## Plugin commands

When a command is not built in, the CLI asks the configured Syrus instance
for commands declared by its enabled, healthy plugins. Those declarations can
add nested commands, positional arguments, typed flags, validation, defaults,
and command help without rebuilding the CLI. The catalog is cached separately
for each instance, refreshed after a short interval with HTTP ETags, and the
last cached copy remains usable when the instance is temporarily offline.
Built-in core commands always win if paths collide. Plugin commands are not
compiled into the Syrus binary.

Local plugin SDK commands are built in. `syrus plugin new NAME` creates a
tested external plugin project; `--frontend`, `--model`, and `--cli` add
optional examples. `syrus plugin validate` and `syrus plugin test` exercise a
project against a release-matched Syrus test host. `syrus plugin dev [DIR]`
starts a throwaway SQLite host, watches one mounted plugin, rebuilds frontend
edits inside the container, and restarts Syrus for Ruby, manifest, or locale
edits. It discards its data on Ctrl-C unless `--keep-data` is set. Run
`syrus plugin capabilities` to list the connected instance's manifest-declared
capability families, providers, keys, tiers, and priorities.

For commands that need local behavior, the CLI next searches `PATH` for an
executable named after the command path. For example, `syrus acme scan ./src`
prefers `syrus-acme-scan` and then `syrus-acme`, passing the unmatched arguments
to the executable. The child receives the selected instance and token as
`SYRUS_URL` and `SYRUS_TOKEN`. Only install `syrus-*` executables you trust;
they run with your normal local permissions and Syrus credentials.

## Installed with the desktop app

If you run the [Syrus desktop app](/docs/desktop), you don't need a
repository clone or Go: the app installs the bundled CLI automatically
when it starts, and re-installs it whenever an app update ships a newer
binary — no step to remember, nothing to keep current. Because the app
already stores its credentials in the CLI's shared `~/.syrus/credentials`
file, the CLI is signed in immediately — no `syrus login` needed. This
also powers the tray's **Checkout** button, which runs `syrus checkout`
under the hood.

If Claude Code or Codex is set up on the machine, the app additionally
offers (once) to add the [Claude Code skill](#claude-code-skill) so agent
sessions can drive Syrus through the CLI; the skill is also available any
time from **Preferences → Local checkout → Add Claude Code skill**. A
**Reinstall CLI** button lives in the same place for the rare case the
automatic install failed.

On macOS, the app installs to `~/.local/bin/syrus`; if that isn't on your
`PATH`, it shows the one-line export to add.

## Build

`bin/setup` builds the CLI automatically as part of the normal dev
setup (skipped with a notice if Go isn't on your `PATH`). Pass
`--install-cli` to also copy the binary onto your `PATH`, and
`--skip-cli` to skip the CLI entirely:

```bash
bin/setup                          # builds cli/bin/syrus
bin/setup --install-cli            # also installs to /usr/local/bin/syrus
PREFIX=~/.local bin/setup --install-cli   # install elsewhere
```

To build (or install) the binary on its own, from the repository:

```bash
cd cli
make build                 # writes bin/syrus
make install               # installs to /usr/local/bin (honors PREFIX)
```

The build writes `bin/syrus`. Put that binary on your `PATH`, or run it
directly from `cli/bin/syrus`.

### Reproduce the CLI visual review

Changes to `cli/**/*.go` select the repository's `CLI TUI` visual-review
target. It builds the same binary and opens the inbox at the same fixed
100-column by 32-row terminal size used by workflow review. To reproduce the
executable path locally from the repository root:

```bash
mkdir -p tmp
mise exec go@1.26.5 -- go build -o tmp/syrus-visual-review ./cli
tmp/syrus-visual-review inbox --watch
```

Use a terminal resized to 100×32, then use the arrow keys to select a Job,
Enter to open its details, and `?` to show keyboard help. The automated review
waits up to 15 seconds for the first inbox screen and requires one quiet second
before each capture. Local reproduction uses your normal CLI credentials;
workflow review uses Syrus's scoped invocation context. Frontend changes still
select the separate browser target and do not start this terminal review.

## Log In

Run `syrus login` once:

```bash
syrus login
```

Under **Credentials → API tokens**, enter a name for this device and select
**Generate token**. Copy the value while it is visible. `syrus login` asks for the Syrus instance URL
and that API token, then writes
`~/.syrus/credentials`:

```text
url=https://syrus.example.com
token=your-api-token
```

When credentials already exist (for example, the desktop app wrote
them), `syrus login` prefills the saved URL and offers to keep the
current token — refreshing a stale token is just Enter, then paste the
new token. For scripting, `--url` and `--token` skip the prompts:

```bash
syrus login --url https://syrus.example.com --token your-api-token
```

If any command answers `401 Unauthorized`, the saved token is stale
(most commonly the instance's database was rebuilt); the error suggests
`syrus login`, and the desktop app heals its own copy automatically the
next time its window is open and signed in.

Inside Syrus-managed workflow and chat runtimes, the CLI does not read a
human user's `~/.syrus/credentials` file. Syrus injects a short-lived
invocation context through `SYRUS_CLI_URL` and
`SYRUS_CLI_INVOCATION_CONTEXT`; commands authenticate as the current run
or chat. Run contexts can access only their Run, Workflow, Job, and repository;
chat contexts can access only their chat; neither can enter the app API admin
namespace. These limits apply to collection results and explicit resource IDs,
even when the underlying user can normally see the requested record. If that
internal context is missing or expires, the CLI reports a runtime
configuration error instead of telling the agent to run `syrus login`.
Internal invocation contexts are read-only by default. Commands that would
mutate Jobs, chats, admin state, or repository settings are rejected and
must use the MCP/admin confirmation flow. Syrus audits each internal CLI
request with command namespace, outcome, and run/job/repository context,
while redacting invocation tokens, credential lease ids, and secret-shaped
values.

Useful runtime-safe examples are the same read commands operators use
locally, but authenticated by the invocation context instead of a credentials
file:

```bash
syrus job show JOB-<id> --json
syrus job log JOB-<id>
syrus job diff JOB-<id>
syrus whoami --json
```

New in-runtime CLI surfaces, such as future target graph query commands or
credential wrapper helpers, should reuse this availability and authentication
layer rather than adding a separate runtime token mechanism.

Syrus Desktop reads and writes the same credentials file. If you have
already run `syrus login`, the desktop app starts authenticated. If the
file is missing or incomplete, the desktop app prompts for the same URL
and API token, validates them against `/api/v1/app/bootstrap`, and saves
the file for both desktop and CLI use. While signed in, the desktop main
process keeps a live connection to the user's app events so native
notifications, tray badge state, and renderer views can react without
opening separate WebSocket connections. `notification_created` events show
OS-level banners using the notification body from Syrus; clicking a banner
opens the matching Job page or pull request in the browser. Users can turn
desktop banners for implemented and failed Jobs on or off from account
preferences in the web UI. The desktop inbox also watches its polled Job
list for in-session transitions to implemented or failed and shows a
native banner for those changes; clicking that banner focuses the tray
popover on the matching Job.

On macOS, Syrus Desktop runs as a menubar app without a Dock icon. The
tray icon shows an unread notification badge when notifications are
waiting. Click the tray icon, or press the configured global keyboard
shortcut (`CommandOrControl+Shift+S` by default), to open or hide the
compact inbox popover. The shortcut can be changed or cleared from
Preferences. The popover shows implemented and failed Jobs, refreshes
every 30 seconds, syncs the unread notification count, and lets you open
the Job in Syrus or open its pull request in your browser when one
exists. Its header bell opens an in-popover notifications page with unread
badges, mark-read actions, Job navigation, and pull request links.
Selecting a row opens an in-popover Job detail view with back navigation,
tabs for the generated summary, test plan, and submitted feedback. The test
plan tab includes a copyable `syrus checkout JOB-<id>` command, and the
same browser, pull request, approval, retry, and checkout actions as the
inbox row stay visible below the tabs. Implemented rows can be approved for
landing directly from the popover, and implemented or failed Jobs can send
follow-up feedback from the detail view. Failed rows can be queued for retry
directly from the row.
Local checkout actions require the `syrus` CLI (the app finds a
`~/.local/bin/syrus` install even though GUI apps get a minimal `PATH`);
when it's missing, the popover shows a banner with a one-click Install
button and disables checkout buttons until it lands. Configure a local projects root in Preferences to
derive `<root>/<repo-name>` paths, or add per-repository absolute path
overrides for repositories that live elsewhere. Desktop delegates
checkout to `syrus checkout JOB-<id>` from the resolved local path, so the
CLI handles branch fetching, dirty working trees, backup branches, and
repository-origin validation. When the popover opens, Desktop runs
`syrus status --json` from the last checked-out or configured local
checkout path. If that checkout is on a Syrus Job branch, the matching
inbox row gets a local badge; branches behind remote show an amber
warning, and hidden or filtered Jobs appear as a compact "Checked out"
status line. After a successful checkout, the popover automatically
navigates to that Job's detail view so the test plan is visible
immediately. Admin users also see subtle footer toggles for pausing or
resuming repository polling and new Run starts, with
confirmation before either switch changes. Right-click the tray icon to
open the connected Syrus instance in your browser, open Preferences, or
quit the app.

Most commands accept a normal user API token and scope themselves to
what that user can see. Commands that operate on instance-wide
administrative surfaces require an admin token.

The generated [CLI command catalog](/docs/generated/cli-catalog) lists every
registered command, its flags, and whether that command supports `--json`.

## Repository Detection

When a command runs inside a GitHub checkout, Syrus reads the `origin`
remote and uses the detected `owner/name` repository. That keeps commands
like `syrus inbox`, `syrus job list`, `syrus job create`, `syrus epic
create`, and `syrus schedule create` focused on the repository in front
of you.

Outside a checkout, list commands fall back to all repositories visible
to the configured user. Creation commands that need a repository require
`--repo owner/name`.

## Chat

Run `syrus` with no subcommand to pick from recent chat sessions or start
a new session:

```bash
syrus
```

The terminal picker groups sessions for the current checkout first. On a
real terminal, the chat itself opens as a full-screen frame with three
regions: a scrollable history pane, a multi-line input area, and a thin
status line showing the chat title/repository and a busy indicator (a
single Latin phrase) while a turn is streaming. Tool calls the agent makes
during a turn render live in the history pane as a compact `› toolname`
line, followed by a one-line result summary — the same format used when
replaying a session's history.

- **Enter** sends the message; **Ctrl+J** inserts a literal newline for a
  multi-line message instead of sending.
- **Up/Down** at the first or last line of the input recalls previously
  sent messages from this session (an in-memory list, not saved across
  sessions); otherwise the arrow keys move the cursor between lines as
  usual.
- **PgUp/PgDn** or the mouse wheel scroll the history pane.
- **Ctrl+C** interrupts the in-flight turn; press it again once idle to
  exit.

When stdin/stdout aren't a real terminal (piped input, scripted use),
Syrus falls back to a plain line-based prompt instead: a compact `>`
prompt, no alt-screen frame, and Ctrl+D to exit.

Pass `--debug` when you need raw stream diagnostics such as MCP sidecar
events and provider result events:

```bash
syrus --debug
```

You can also send one message to an existing chat session:

```bash
syrus chat list
syrus chat list --json
syrus chat new
syrus chat new --repo tkadauke/myapp --json
syrus chat 123 "Inspect the queued proposals"
```

`chat list` prints chat IDs for scripted use. It scopes to the current
GitHub `origin` repository when run from a checkout, accepts `--repo
owner/name` to choose another repository, and accepts `--all` to list
every chat your account can see. `chat new` creates a chat attached to the
current repository by default; pass `--repo owner/name` to choose one or
`--no-repo` for an unattached chat. Both commands support `--json`.

When an interactive chat turn proposes a Job or Epic, the CLI pauses and asks
whether to confirm (`c`) or skip (`s`) the proposal before returning to the
input. Other answers re-display the prompt. With piped input, proposal prompts
never consume the next message: Syrus leaves each proposal pending and prints
its slug. The one-shot `syrus chat` command exits non-zero when it leaves a
proposal pending so scripts cannot mistake the turn for a confirmed proposal.

## Inbox

`syrus inbox` opens an interactive review queue for implemented Jobs
awaiting approval and failed Jobs awaiting retry:

```bash
syrus inbox
syrus inbox --watch
syrus inbox --repo tkadauke/myapp
```

The inbox keeps a stable list while you work through it. New items appear
at the bottom, and items become read after you approve, retry, open a PR,
check out a branch, view a diff, or view a log.

Common keys:

| Key | Action |
| --- | --- |
| `j` / `down` | Move down |
| `k` / `up` | Move up |
| `a` | Approve an implemented Job |
| `r` | Retry a failed Job |
| `o` | Open the PR |
| `s` | Open the Job in Syrus |
| `c` | Check out the Job branch |
| `d` | View the diff in `$PAGER` |
| `l` | View the log in `$PAGER` |
| `f` | Cycle the filter: all, implemented, failed |
| `R` | Refresh |
| `?` | Toggle help |
| `q` | Quit |

The header always shows the active filter. Filtering keeps your selected Job
selected when it is still visible, survives automatic refreshes, and shows a
hint when no Jobs match.

With `--watch`, an empty inbox stays open and refreshes every 30 seconds.

## Diff Review

`syrus review` is the scriptable home for diff review comments. It lives as
one top-level command group, instead of under `syrus job`, so review does not
grow a second duplicate command path alongside the existing approval,
checkout, and test-plan aliases.

```bash
syrus review list JOB-123 --json
syrus review add JOB-123 --path app/models/widget.rb --line 42 --body "Please add a regression spec."
syrus review submit JOB-123 --comment-id 987
syrus review resolve JOB-123 987
syrus review reply JOB-123 987 --body "Fixed in the latest push."
```

`list` accepts `--json`, `--version`, `--all-versions`, `--state`, `--path`,
and `--surface`. Mutating commands are flag-driven and work without a TTY.
Job references accept `JOB-123`, `job-123`, bare numeric IDs, and slugs.

## Jobs

Use `syrus job` commands for direct Job work:

```bash
syrus job list --limit 20
syrus job list --state running
syrus job list --repo tkadauke/myapp
syrus job list --proposer adrian
syrus job search "dark mode"
syrus job show 456
syrus job log 456
syrus job watch 456
syrus job diff 456
syrus job create
syrus job approve 456
syrus job unapprove 456
syrus job cancel 456
syrus job retry 456
syrus job rebase 456
syrus job start 456
syrus job pause 456
syrus job unpause 456
syrus job stop-landing 456
syrus job move-to-backlog 456
syrus job release-from-backlog 456
syrus job accept-triage 456
syrus job reject-triage 456
syrus job reopen 456
syrus job close-investigation 456
syrus job check-mergeability 456
syrus job recheck-pr-checks 456
syrus job resume 456 --source-run 789
syrus job retry-step 456 --workflow 321
syrus job retry-step 456 --workflow 321 --guidance "Regenerate the fixture first"
syrus job push-commits 456 --workflow 321
syrus job stop-run 456 --run 789
syrus job diagnose 456 --run 789
syrus job checkout 456
syrus job test-plan 456
syrus job open 456
```

`syrus job log` follows the current Run across workflow step boundaries and
exits when the Job closes. Use `--json` for a single transcript snapshot.

Job listing defaults to `--state open`, which is an alias for active
work. Use a concrete state such as `queued`, `running`, `implemented`,
`failed`, `approved`, `landing`, or `closed`, or use `--state all` to
disable state filtering.

Commands that accept a Job ID also accept `JOB-<n>` (e.g. `JOB-456`) and
human-readable slugs derived from the job title (e.g.
`syrus job show repair-aqueduct`). The same applies to `syrus checkout`,
`syrus test-plan`, and `syrus approve`.

`job create` prompts for a title and multi-line description, defaults to
the current checkout repository, and accepts `--repo owner/name` and
`--yes`. For non-interactive callers, pass `--title` plus `--prompt`,
`--body`, `--body-file`, or `--file -`; body files preserve blank lines. On
success it prints the created `JOB-<number>` ref. Optional flags set fields
the API already accepts but that the interactive prompt does not ask for:
`--priority` (`urgent`, `high`, `medium`, or `low`; omitted defaults to
`medium` server-side), `--agent` (an agent provider slug from an enabled
provider plugin, e.g. `claude`, `codex`, `agy`, or `muse`), `--epic` (an
Epic to attach the job to, as `EPIC-<number>` or a slug — resolved before
any interactive prompt), `--depends-on` (repeatable; accepts `JOB-<id>` for
existing Jobs or a proposal slug and is sent with the create request), and
`--owner` (the numeric user ID of a repository member to assign as owner).
These are optional and omitted entirely from the request when not passed,
rather than sent as blank values.

Job lifecycle commands are intentionally limited to actions that are useful
from a script or terminal review loop. Destructive branch-output recovery
actions such as force-pushing a workflow workspace over a PR branch or
discarding branch output stay on the web/admin surfaces where the operator
can inspect the surrounding state first.

`job log` pages completed transcripts through `$PAGER` and streams
running transcripts until the Job finishes or the command is interrupted.
`job diff` fetches the pull request diff through Syrus' GitHub
credential; if no GitHub token is available, it prints the PR URL.

`job show`, `job list`/`job search`, `job log`, `job watch`, and `job diff`
all accept `--json`, matching `syrus status --json`: instead of the
human-readable rendering, they print the already-fetched API response as
JSON on stdout for scripting and the desktop app. `--json` disables the
polling behavior of `job log` and `job watch` — each prints a single
snapshot of the current transcript or Job state and exits rather than
following it.

`job list`/`job search` also accept `--repo owner/name` to scope results to
one repository, overriding auto-detection from the current checkout; without
it they fall back to the detected repository (or all repositories visible to
the user, outside a checkout), same as `syrus jobs` and `syrus inbox`.

`job checkout` verifies that the current checkout matches the Job's
repository, fetches the Syrus branch from `origin`, and checks it out. If the
remote Syrus branch was force-pushed, checkout refreshes the local branch to the
new remote head; when that branch is already checked out, local changes must be
committed or stashed first. After a successful checkout, the CLI runs any
`.syrus.yml` `hooks.post_checkout` commands from the repository root and
stops if one fails. It skips hooks for external-PR Jobs because their branches
may contain contributor-controlled configuration. Pass `--no-hooks` to skip
hooks for any other Job checkout.

For `syrus checkout EPIC-N --complete`, hooks run only when every child Job is
trusted. A merge train or linear stack containing an external-PR Job skips
hooks even when the final branch belongs to another Job.

If `<arg>` doesn't resolve to a Job or Epic (the API responds 404), `syrus
checkout` falls back to treating it as a plain git branch name — e.g. `syrus
checkout main` or `syrus checkout a-teammates-feature-branch`. This fallback
is a plain fetch + checkout with no repository-slug matching (there's no Job
to compare against) and none of the force-reset/backup-branch behavior a Job
branch checkout uses (that machinery exists only because Syrus force-pushes
agent commits onto Job branches). It fails with a clear error instead of
silently discarding work if local changes would be overwritten or the local
branch has diverged from `origin`, and it fails with a "not found" error if
the branch doesn't exist locally or on `origin`. It runs no `.syrus.yml` hooks
because an arbitrary branch is not a trusted source of local commands, and it
has no Job to report a test-plan hint for. A non-404 API
error (e.g. a network failure or server error) is surfaced as-is and does not
trigger the branch fallback.

`syrus checkout EPIC-N --complete` (where `N` is the Epic number, or the
argument is a human-readable slug such as `EPIC-add-auth-system`)
automatically selects the single branch that contains all of the Epic's
implemented changes and checks it out, without opening the interactive
picker. It uses a two-step algorithm:

1. If the Epic has an active merge-train integration branch (set by
   `merge_train_build` and not yet landed), that branch is checked out
   directly — it is, by construction, a descendant of all member branches.
2. Otherwise, Syrus fetches all implemented job branches and finds the one
   that is a git descendant of every other (i.e. the "tip" of a linear
   stack). If exactly one such branch exists it is checked out; if the
   branches are not linearly stacked the command fails with an error
   suggesting `syrus checkout EPIC-N` for manual selection.

`--complete` is useful after an Epic's Jobs have been reviewed and merged
in sequence, or when working with a stacked-branch workflow where one
branch is explicitly built on top of another.

## Test Plans

Both `syrus test-plan` and `syrus job test-plan` read the same
user-visible Job test plan. They accept a numeric ID, a `JOB-<n>` slug,
or a human-readable slug derived from the Job title:

```bash
syrus test-plan JOB-456
syrus job test-plan 456
syrus test-plan repair-aqueduct
```

When you are already on a Syrus Job branch, the argument is optional:

```bash
syrus test-plan
```

It infers the Job from branches like `syrus/issue-42-456`,
`syrus/direct-456`, `syrus/scheduled-10-456`, and `syrus/local-456`.
The command prints the Job's test plan as a numbered checklist.

After reviewing and testing locally, approve from the terminal:

```bash
syrus approve JOB-456
```

On success, Syrus queues the landing workflow.

## Local Status

`syrus status` reports whether the current checkout is on a Syrus Job
branch and whether that branch is behind `origin`:

```bash
syrus status
syrus status --json
```

On a Job branch, it fetches the matching remote branch before counting
commits behind:

```text
JOB-91 (syrus/direct-91) — up to date
JOB-91 (syrus/direct-91) — ⚠ 2 commit(s) behind remote
```

The JSON form is intended for desktop and scripting integrations:

```json
{"job_id":91,"branch":"syrus/direct-91","behind":2}
```

When the current branch is not a Syrus Job branch, it prints `Not on a
Syrus job branch.` or returns `{"job_id":0,"branch":"","behind":0}` with
`--json`.

## Local Mode

`syrus local` pairs this machine to a Syrus chat session so the chat agent
can read and write files, run shell commands, and inspect git state
directly on your machine instead of a server-side clone:

```bash
syrus local --chat 123 --token abc123...
```

It requires the `local_mode` Labs feature flag to be enabled on your Syrus
instance and a chat session already switched to Local mode. Pairing starts
from the chat UI, not the CLI: while a chat is in Local mode and not yet
connected, Syrus shows a banner with the exact `syrus local --chat
<chat_session_id> --token <auth_token>` command to copy and run. Running it
opens a persistent reverse WebSocket tunnel from your checkout to the Syrus
backend and reconnects automatically (with backoff) if the connection
drops; press Ctrl+C to disconnect cleanly. The CLI authenticates the WebSocket
handshake with an HTTP authorization header so the long-lived account token is
not included in the request URL or exposed to proxy access logs.

In a group chat, only the chat owner can create or remove this daemon pairing.
Other participants can see whether Local Mode is connected, but cannot attach
their own daemon to the chat or disconnect the owner's machine.

While connected, read-only tool calls run immediately. File writes and shell
commands first appear in chat as pending actions; Syrus does not send them to
the local daemon until you confirm. Confirming a write or command approves
that exact payload for the same chat session, so repeating the same test
command can run without another confirmation, but the approval does not apply
to other chats.

The command prints concise activity for each tool call the chat agent runs
locally, including start lines and short completion summaries without dumping
full file contents, diffs, or command output:

```text
Connected to Syrus chat session #123 (acme/widget on feature-branch)
› read_file(app/models/job.rb)
  ⎿ read 4821 bytes
› run_command(bin/rails test test/models/job_test.rb)
  ⎿ exit 0 stdout: 12 runs, 31 assertions, 0 failures, 0 errors, 0 skips
```

Failed or cancelled command activity is marked with `⎿ ✗` and includes the
exit code, killed state, and short stdout/stderr previews when available.

Flags:

| Flag | Description |
| --- | --- |
| `--chat` | Syrus chat session id from the pairing command (required) |
| `--token` | Pairing auth token from the pairing command (required) |
| `--dir` | Path to the git repository (defaults to the current directory) |

The command must run inside a git repository (or point `--dir` at one); it
derives the repository slug from the `origin` remote and reports the
current branch when it connects. Local Mode intentionally bypasses graders,
the landing queue, and other Syrus automation, so treat the pairing token
as sensitive — it grants read access immediately and confirmed file/command
access to this machine for the lifetime of the paired chat session.

## Deploy

```bash
syrus deploy OWNER/REPO
syrus deploy OWNER/REPO --sha <commit>
```

Requests a deploy of a repository's default branch (or a given sha) without
needing a Job — intended for the end of a repository's own landing script. The
repository needs a `deploy:` block in `.syrus.yml`; the request goes through the
same admission (concurrency guard and `min_interval_minutes` throttle) as a
continuous deploy.

## Epics

Use `syrus epic` to inspect and create Epics:

```bash
syrus epic list
syrus epic list --repo tkadauke/myapp
syrus epic list --proposer adrian
syrus epic search "launch"
syrus epic show EPIC-12
syrus epic create
syrus epic create --repo tkadauke/myapp --title "Launch checklist" --file ./epic.md --start --yes
syrus epic open EPIC-12
```

`epic create` detects the repository from the current GitHub checkout, or
accepts `--repo owner/name`. It prompts for a title and multi-line
description when `--title` and body flags are absent; scripts can pass
`--title` with `--prompt`, `--body`, `--body-file`, or `--file -` to read the
description from stdin. `--start` requests an immediate start, but a bare CLI
create has no child Jobs and therefore returns an explicit validation error
instead of silently creating an unstarted Epic. Once confirmed child work is
attached, starting records `in_progress` intent even if dependencies still
block child execution. Use `--yes` to skip the confirmation prompt. On success it prints the created
`EPIC-<number>` ref plus the Epic URL.

`epic list`/`epic search` and `epic show` also accept `--json` for the
same JSON-on-stdout behavior as the Job commands above. `epic list`/`epic
search` also accept `--repo owner/name`, overriding auto-detection the same
way as `job list`/`job search`, and `--proposer <handle>`.

## Repositories and Identity

These commands show the configured account and visible repositories:

```bash
syrus whoami
syrus repo list
syrus jobs
syrus jobs --repo acme/widgets
syrus jobs --closed
syrus jobs --proposer adrian
```

`syrus whoami` and `syrus repo list` accept `--json` too.

`jobs` lists active Jobs across repositories by default and can scope
to one repository.
Job tables and `syrus job show` display the proposer handle when present.

## Schedules

Schedule commands are contributed by the bundled `scheduled_tasks` plugin
rather than built into the CLI core, and use the app scheduled-task API:

```bash
syrus schedule list
syrus schedule create
syrus schedule show 42
syrus schedule delete 42
syrus schedule run 42
```

`schedule list` scopes to the current checkout when possible and
otherwise shows all schedules. `schedule create` must run from a
configured repository checkout because scheduled tasks are
repository-owned.

## Kubernetes clusters

`syrus k8s` commands are discovered from the configured instance and handled
by the bundled `k8s_cluster` plugin. They browse clusters registered from
Admin -> Kubernetes Clusters, using the same authorization and services as
the web UI's cluster browser and the agent's
`k8s_cluster_*` chat/workflow tools call:

```bash
syrus k8s clusters
syrus k8s namespaces --cluster 1
syrus k8s pods --cluster 1 --namespace web
syrus k8s deployments --cluster 1
syrus k8s services --cluster 1
syrus k8s nodes --cluster 1
syrus k8s pvcs --cluster 1
syrus k8s events --cluster 1
syrus k8s logs web-abc123 --cluster 1 --namespace web --container app --tail 100
syrus k8s overview --cluster 1
```

`--cluster` is required whenever more than one cluster is registered;
with exactly one registered cluster it is inferred automatically. All
resource commands except `nodes` and `overview` accept `--namespace` to
restrict the listing; omitting it lists across every namespace, the same
as `kubectl get <kind> -A`. These commands require an admin API token.

This command group is read-only. The plugin's cluster actions (deleting a
pod, restarting a rollout, scaling a deployment, cordoning a node) are
only exposed as MCP tools today, with no backing REST endpoint for the
CLI to call — the CLI does not duplicate them.

## Credential Store

`syrus credential` metadata commands are discovered from the configured
instance and handled by the bundled `credential_store` plugin.
`syrus credential_store` remains an alias for older scripts. The command group
provides safe discovery for credential type declarations and credential handles
without printing encrypted payloads:

```bash
syrus credential types
syrus credential credentials
syrus credential credentials --type credential_store.url_token
```

The locally distributed `syrus-credential` executable supplies the runtime
lease and process-wrapper commands:

```bash
syrus credential lease deploy-token \
  --type credential_store.url_token \
  --purpose deploy \
  --tool deploy.push \
  --target-json '{"host":"api.example.com"}'
```

`lease` requires Syrus-managed runtime authentication through
`SYRUS_CLI_INVOCATION_CONTEXT`; a normal saved CLI API token can list safe
metadata but cannot request broker leases. Lease output contains only metadata
such as lease id, credential id/name/type, safe metadata, purpose, tool, and
expiry. It does not print credential payload material.

For SSH deployment scripts, `ssh-agent` requests an `ssh_private_key` lease,
starts a short-lived local agent, loads the key through `ssh-add`, exports only
`SSH_AUTH_SOCK` to the child command, and tears down the agent and temporary
files on exit:

```bash
syrus credential ssh-agent --credential homeassistant-ssh -- ./deploy.sh
```

The wrapper audits the credential handle, current runtime context, wrapper
command namespace, child exit status, and duration without logging the private
key, passphrase, or child command arguments.

Repository-owned deploy/debug scripts can advertise the wrapper they expect in
`.syrus.yml` without hardcoding secrets:

```yaml
scripts:
  deploy:
    run: ./deploy.sh
    allow_agent_invocation: true
    credentials:
      - credential: homeassistant-ssh
        type: ssh_private_key
        wrapper: ssh-agent
        purpose: deploy
        target:
          host: ha.example.com
```

That declaration names only a credential handle and safe target metadata. The
operator still creates the encrypted credential in Credential Store, scopes it
to the user/repo/team/instance as appropriate, and sets allowed surfaces/tools
such as `workflow` and `credential.ssh-agent`. Agents may invoke the wrapper
from a Syrus runtime only when the script intent is declared or explicitly
approved and the credential policy authorizes the current run. Transcripts show
the wrapper command and handle, not plaintext key or token material.

## Search

`syrus search` is contributed by the bundled `global_search` plugin and
calls the same unified search endpoint the app's search bar uses to rank
results across Jobs, Epics, chats, and repositories in one query:

```bash
syrus search "dark mode"
syrus search deploy --type job,chat
syrus search syrus --type repository
syrus search deploy --limit 10
syrus search deploy --json
```

Job and Epic results match proposer handles as well as their usual indexed text.

`--type` restricts the search to a comma-separated list of `job`, `epic`,
`chat`, and/or `repository`; omitting it searches all four. Repository names
and full slugs are matched exactly and case-insensitively. `--limit` caps the number
of results (server default: 30, capped at 100). Results print as a
compact one-line-per-result table grouped by type, in the order each
type first appears in the server's relevance ranking. `--json` prints
the raw API response instead, including the facet/filter payload the web
UI's search page uses.

A query under two characters is rejected by the server; the CLI surfaces
that error message as-is rather than duplicating the validation.

## Design Docs

`syrus docs` is contributed by the bundled `design_docs` plugin and reads
the same app API the web UI's Design Docs page and the chat
`read_design_doc`/`list_design_docs` MCP tools call:

```bash
syrus docs list
syrus docs list --repo acme/widgets
syrus docs show DOC-10
syrus docs show 10
```

`docs list` scopes to the current checkout when possible (or to
`--repo owner/name` when given) and otherwise lists every doc you can
see; an unrecognized `--repo` is an error, but a checkout-detected repo
that Syrus doesn't know about quietly falls back to the unscoped list.
`docs show` accepts either a `DOC-<id>` reference or a bare numeric id
and pages the doc's rendered body through `$PAGER`, the same as
`syrus job log`. This command group is read-only — proposing a doc,
commenting, or suggesting a change are chat/proposal-flow features with
no CLI equivalent. If the `design_docs` plugin is disabled, both
commands surface the API's `plugin_disabled` error message as-is.

For agent integrations, `read_design_doc` applies its 64 KiB limit per call,
not per document. Full responses identify the exact Design Doc version and
returned Markdown byte range. When `truncated` is true, pass `next_cursor` back
as `cursor`; the integrity-protected cursor remains pinned to that version even
if the document is edited between calls. Discussion and suggestions appear on
the first page only and do not consume the Markdown page budget.

## Spending insights

`syrus insights spending` is contributed by the bundled `spending_insights`
plugin and reads the same app API that backs the web UI's `/insights/spending`
page — cost rollups from `Run#cost_usd` and `ChatSession#cumulative_cost_usd`:

```bash
syrus insights spending
syrus insights spending --since 2026-06-01 --until 2026-06-30
syrus insights spending --group-by user
syrus insights spending --group-by epic
syrus insights spending --group-by trigger_kind
syrus insights spending --json
```

`--since`/`--until` take `YYYY-MM-DD` dates and are passed straight through
as the API's date window; omitting either lets the server apply its own
default (a 90-day trailing window). `--group-by` picks which breakdown table
prints below the headline totals: `repo` (default), `user`, `epic`, or
`trigger_kind` — the same breakdowns the web page's dashboard shows. There is
no `agent_provider` breakdown in the API response (only an `agent_provider`
*filter*, which this v1 command does not expose), so it is not a `--group-by`
option. `--json` prints the full raw API response instead of the summary,
including the top-runs and trend detail the text summary omits.

Access control is entirely server-side and this command does not try to work
around it: non-admins always see only their own spend, and admins see
instance-wide totals across every user — the command renders whichever scope
the API says it used.

## Claude Code skill

The CLI can teach Claude Code how to drive Syrus:

```bash
syrus skill install                       # writes ~/.claude/skills/syrus/SKILL.md
syrus skill install --dir /path/to/skills # custom skills directory
```

The skill describes the command surface (inbox, job view, test plans,
checkout, approve, chat) and its guardrails — approve only on explicit
user instruction, never check out over a dirty working tree, prefer
read commands when the user is reviewing. With it installed, a local
Claude Code session can triage your Syrus inbox, read a test plan,
check the branch out, and run it — all through the same CLI you use.
New agent sessions pick the skill up automatically; the desktop app's
CLI install step offers it as a checkbox.

## Troubleshooting

If credentials are missing or incomplete, the CLI prints:

```text
Run 'syrus login' to set up your Syrus instance URL and API token.
```

If a command is running inside a Syrus worker and the internal invocation
context is missing, the CLI instead reports that `SYRUS_CLI_URL` or
`SYRUS_CLI_INVOCATION_CONTEXT` is missing. That is an instance runtime
configuration issue, not something to fix with `syrus login`.

If a repository-scoped command cannot detect a checkout, run it from a
GitHub repository or pass `--repo owner/name` when the command supports
it. If `checkout` refuses to run, compare the current `origin` remote
with the Job's repository; Syrus deliberately avoids checking out a
branch into the wrong repository.
