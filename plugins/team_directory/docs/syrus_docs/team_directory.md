# Team Directory

The `team_directory` plugin provides a read-only directory of people using a
Syrus instance. It is disabled by default and can be toggled in **Admin →
Plugins**.

## What operators can see

The Team page at `/profiles` shows safe profile summaries and counts for each
operator. `/profiles/:id` shows one person's role, optional public profile
details, work counts, recent jobs and epics, and active repositories. When an
operator views their own directory profile, an **Edit profile** action opens
the existing account profile editor; other operators' profiles remain
read-only.
The payload excludes email addresses, credentials, agent-provider settings,
and other private user configuration.

Every page and API endpoint requires an authenticated operator. The directory
does not grant access to linked work, allow editing another operator, or alter
core team authorization. Its self-profile action only links to the existing
account editor.

## Go to…

On multi-user instances, **All** can find directory profiles by name or GitHub
handle. Start a query with `@` to search handles only. A result opens the
person’s read-only profile. Profiles without a public name or handle are
omitted, and email addresses are never used as search terms or labels.
Disabling Team Directory also makes saved profile destinations unavailable.

## Single-operator instances

With fewer than two users, the Team sidebar item is hidden. Direct routes and
the authenticated API remain available, and `/profiles` displays a
single-user explanation. This keeps local installations uncluttered without
making the feature behave like missing data or an authorization failure.

## Routes

- `GET /api/v1/app/profiles` — paginated profile summaries and cached
  aggregate work counts. Use `q` to search names and GitHub handles.
- `GET /api/v1/app/profiles/:id` — one profile and bounded recent work.
- `/profiles` — the Team directory.
- `/profiles/:id` — an operator profile.

## Enable and disable semantics

Disabling `team_directory` removes its sidebar and frontend contributions and
makes its plugin API routes unavailable through the standard plugin gate. It
does not remove users or change authorization, jobs, epics, or repositories.
Re-enabling the plugin reconstructs the views from those existing core
records; the plugin owns no directory data that needs restoration.
