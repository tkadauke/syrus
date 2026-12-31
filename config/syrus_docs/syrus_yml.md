# .syrus.yml Reference

The `.syrus.yml` file configures how Syrus prepares the workspace, runs
graders, starts previews, and handles optional features like adversarial review
and coverage reporting. Small repositories can keep a single root `.syrus.yml`.
Monorepos can add nested `.syrus.yml` files in project directories when those
directories need their own workflow metadata. For a staged adoption guide with
examples, see `monorepo_adoption.md`.

For safety, each file is limited to 1 MiB and YAML aliases/anchors are not
supported. Repeat shared values explicitly. YAML values that would create Ruby
objects, such as unquoted dates, timestamps, or symbols, are rejected as
configuration errors; quote them when they are intended to be strings.

## Project-aware configuration model

Syrus always reads the root `.syrus.yml` when one exists. It also automatically
discovers nested `.syrus.yml` files below the repository root and compiles each
one into the repository's TargetGraph. Discovery is literal and explicit: a
directory becomes project-aware only by containing a committed `.syrus.yml`.
Syrus does not infer projects from `package.json`, `go.mod`, Rails layouts, or
other repository conventions.

Nested discovery skips `.git/`, `.syrus/`, and directories git reports as
ignored. Discovered files are processed in deterministic path order after the
root file. If one nested file has invalid YAML or invalid local config, Syrus
skips that file's project/targets, records diagnostics, and continues compiling
the rest. Structural graph errors such as duplicate project ids, duplicate
target labels, invalid dependency labels, or dependency cycles fail graph
compilation with an error naming the owning `.syrus.yml` where possible.

### Projects vs. targets

Project-aware `.syrus.yml` uses two related concepts:

- **Project** — an operator-facing boundary: which preview to start, which
  checkout hooks apply, which visual/adversarial review policy applies, and
  which coverage policy owns a report. A project is named by the optional
  `project:` block, or inferred from the file location.
- **Target** — an execution graph node: a grader, formatter, generator,
  builder, prepare action, library, application, or repo check. Targets answer
  what command or dependency node is affected by a change.

Declaring `project:` names the project; it does not run commands. Commands come
from legacy executable sections (`prepare:`, `formatters:`, `generated:`,
`grade:`) or from explicit `targets:` entries.

### Legacy sections as graph targets

Root and nested legacy sections compile into canonical target labels:

| Section | Root label shape | Nested label shape | Target kind |
|---|---|---|---|
| `prepare:` | `//:prepare` | `//path:prepare` | `prepare` |
| `formatters:` | `//:format/0` | `//path:format/0` | `formatter` |
| `generated:` | `//:generate/0` | `//path:generate/0` | `generator` |
| `grade:` | `//:grade/name` | `//path:grade/name` | `grader` |

Legacy formatter, generator, and grader file selectors are resolved relative to
the `.syrus.yml` that declared them. In a nested file, an entry with no explicit
selector defaults to that nested project directory. In the root file, the same
rules preserve the legacy repository-wide behavior.

Legacy executable targets also gain an implicit dependency on the root
repository target (`//:repo`) plus any `deps:` they declare. Explicit
`targets:` entries do not gain that implicit root dependency; they depend only
on the labels listed in `deps:` or `dependencies:`.

### Compatibility guarantee

Root-only repositories keep their existing behavior. A repository with only a
root `.syrus.yml` still gets the implicit root project (`repo`) and the same
root prepare, formatter, generator, grader, preview, review, coverage, deploy,
and deployment-stage behavior it had before project-aware monorepo support.
Adding nested `.syrus.yml` files is an opt-in way to add project metadata and
project-scoped graph targets; it does not make Syrus guess new projects from
the rest of the tree.

### Section scope at a glance

| Section | Root `.syrus.yml` | Nested `.syrus.yml` |
|---|---|---|
| `project:` | Names the implicit root project; `id` must stay `repo` and `path` must stay empty. May declare implementation `capabilities`. | Names the nested project; `id`, `label`, `kind`, `path`, and implementation `capabilities` can override directory-derived metadata. |
| `prepare:` | Automatic workflow setup baseline. Also compiles to `//:prepare`. | Compiles to a project prepare target such as `//apps/web:prepare`; runs only through target prepare paths. |
| `formatters:` | Legacy formatter config and formatter targets. | Project formatter targets with relative file scopes; target-aware runtime is still staged. |
| `generated:` | Legacy generator config and generator targets. | Project generator targets with relative source/output scopes; target-aware runtime is still staged. |
| `grade:` | Legacy workflow grader plan plus grader targets. | Project grader targets for graph tooling and dependency analysis; root grader fanout remains the normal workflow validation path. |
| `targets:` | Explicit repository/package targets. | Explicit project/package targets. |
| `scripts:` | Named repository-owned script declarations, including any credential handles they expect wrappers to lease. | Parsed as ordinary project metadata; agent invocation policy is still evaluated against the current run/chat context and credential scope. |
| `preview:` | Root preview, preserving legacy behavior. | Project preview; Job previews select affected preview-capable projects. |
| `visual_review:` | Root visual review settings. | Project visual review settings used with affected project previews. |
| `adversarial_review:` | Repo-wide criteria. | Criteria added only when the project is affected. |
| `security_review:` | Repo-wide security criteria. | Criteria added only when the project is affected. |
| `coworker_review:` | Explicit repository gate and repo-wide criteria. | Criteria added only when the project is affected. |
| `review_notes:` | Repo-wide Review Notes policy. | Review Notes policy added only when the project is affected. |
| `coverage:` | Repository-wide coverage plan. | Project coverage plan selected when the project is affected. |
| `hooks.post_checkout:` | Always runs after `syrus checkout`. | Runs when the checked-out diff touches the project, or as a fallback when the CLI cannot compute the diff. |
| `deployment_stages:` | Repository-scoped stage tracking. | Not supported; nested declarations are rejected. |
| `deploy:` | Repository deploy command. | Parsed as ordinary config, but deploy workflows are repository-level; keep deploy config in the root file. |
| `merge_train:` | Repository merge-train escalation semantics. | Parsed as ordinary config, but merge trains are repository-level; keep escalation policy in the root file. |
| `external_prs:` | Ingest classification and the bot-authored PR policy (`external_prs.bot_prs`, see `external_pr_ingestion.md`). | Parsed, but only the root file's policy is read. |
| `target_graph.imports:` | Explicit build-system graph imports. | Not imported from nested files; declare imports at the root. |

### merge_train

`merge_train:` takes two optional keys, `failure_policy` and `failure_rungs`.

`merge_train.failure_policy` is an ordered escalation ladder for failed merge
trains. It belongs in `.syrus.yml` because the rung order expresses repository
workflow semantics: which recovery strategies are acceptable, and in what
order Syrus should try them.

```yaml
merge_train:
  failure_policy:
    - keep_assembly
    - restart
```

Attempt 1 starts at the first rung, attempt 2 at the second rung, and attempts
past the end of the list fall back to `restart`. Unknown rung names are
skipped, so a repository can commit a future ladder before every named rung is
implemented by the running Syrus instance. The walk is bounded by the same
automatic retry budget used for workflow repairs, and so is the instance
default below — past the budget every repository gets `restart`, laddered or
not.

Currently implemented rungs:

- `restart` tears down the failed assembly and returns members through normal
  landing-failure handling.
- `keep_assembly` preserves the existing train and integration branch when the
  failure is not attributable to a member's own code.
- `keep_fixes` does everything `keep_assembly` does, and additionally keeps the
  integration branch after the train IS torn down, so the replacement train can
  replay the landing fixes committed during the grade loop.

A failure counts as not-the-member's-fault when it is retryable or occurs in a
train-level step before member code is exercised: assembly, reconciliation, or
landing.

`merge_train_build` is deliberately not on that list — a conflict while rebasing
members into the integration branch is a member's fault — and neither is the
grade loop or `prepare`. An unclassifiable failure stays attributable, so the
default remains conservative.

Preserving a train is a scheduling decision, not just a verdict. A rung that
keeps the assembly also schedules the relaunch that continues it: an automatic
retry attempt, visible on the Job alongside every other retry, that resumes the
preserved workflow from the step that failed so the integration branch and
grades already earned are reused. The attempt is what
advances the ladder, so a train that keeps failing the same way escalates to the
next rung and eventually to `restart` instead of preserving itself forever.

If that relaunch cannot be scheduled — the workspace has already been swept,
there is no failed step left to resume, or the attempt itself cannot be written
— the train is *not* preserved. It is torn down for its real failure reason, the
same answer the ladder gave before preservation existed. The same applies when a
scheduled relaunch then fails to start: the train ends on the cause, not on the
reconciler's stale-train verdict, which is what an operator needs to read.

Every resolution is recorded on the Job: the rung, the attempt number, the
classification, the failed step, and both `retryable` and `preservable`, plus
whether the train was preserved, which relaunch owns it, and why preservation
was refused when it was. When a `multisect` rung declines to start, the reason is
logged too rather than returning a bare false.

When `merge_train.failure_policy` is confirmed absent, Syrus falls back to the
instance `AppSetting.merge_train_failure_policy` compatibility default. If
Syrus cannot parse or read the repository's default-branch `.syrus.yml`, it
uses the conservative `restart` behavior instead of applying the instance
default.

`merge_train.failure_rungs` is a separate, optional list of enabled
failure-response rungs. Today the only
supported value is `multisect`; any other value is a parse error. A single
string is accepted as well as a list.

```yaml
merge_train:
  failure_rungs: [multisect]
```

The multisect section width is instance-wide:
`AppSetting.merge_train_multisect_section_width` controls how many sections the
walk uses per round. It must be between 2 and 16 and defaults to 4. Wider values
spend more concurrent focused grades per round to reduce wall-clock rounds, so
raise the setting only when the instance's worker/build capacity can absorb the
extra subset builds. The rung runs as visible prepare/evaluate/collect Steps
inside the failed merge-train workflow; with distributed workflow DAG execution
enabled for the repository, each focused section evaluation gets its own
immutable-source workspace and Run. Terminal multisect results are record-only
and preserve the train for the next rung or operator review.

### capabilities

`capabilities:` describes the worker traits needed to execute implementation
work or an executable target. It is separate from workspace placement policy:
capabilities choose an eligible worker/backend; placement policy describes how
source is materialized.

`os` is the only supported dimension. It accepts `linux` or `macos` and must
name exactly one host OS when present. Every other key is rejected. Ruby,
Node, Chromium, Xcode, architecture, toolchains, simulators, and other
dependencies belong in preparation or executable commands, never in worker
admission capabilities.

Use project-level capabilities as implementation hints:

```yaml
project:
  id: ios
  label: iOS App
  capabilities:
    os: macos
```

Use target-level capabilities on executable target declarations or legacy
grader steps:

```yaml
targets:
  - name: ios-build
    kind: builder
    run: xcodebuild build -scheme MobileApp
    capabilities:
      os: macos

grade:
  - name: backend
    run: bin/rspec
    capabilities:
      os: linux
```

Invalid capability maps fail parsing with the owning field path, such as
`project.capabilities.os` or `grade.steps[0].capabilities.feature`.
Imported build-system graph providers may also supply capabilities; `.syrus.yml`
overlays can add them to imported targets without redefining the imported
graph structure.

### iOS projects and Xcode targets

iOS work is modeled as a macOS project plus executable targets that run Xcode
and simulator commands. Use only `os: macos` for placement; express scheme,
workspace/project, destination, and output details in the target command.
A monorepo should put an iOS `.syrus.yml` next to the app project:

```yaml
# apps/ios/.syrus.yml
project:
  id: ios
  label: iOS App
  kind: ios_app
  capabilities:
    os: macos

targets:
  - name: app-sources
    kind: application
    sources:
      - "App/**/*.swift"
      - "MobileApp.xcodeproj/**"

  - name: test
    kind: grader
    run: >
      xcodebuild test
      -workspace MobileApp.xcworkspace
      -scheme MobileApp
      -destination 'platform=iOS Simulator,name=iPhone 16,OS=latest'
      -derivedDataPath "$PWD/.syrus/DerivedData"
      -resultBundlePath "$PWD/build/syrus/MobileApp.xcresult"
      CODE_SIGNING_ALLOWED=NO
      CODE_SIGNING_REQUIRED=NO
    deps: [":app-sources"]
    phases: [review, landing, ci]
    timeout_minutes: 45
    capabilities:
      os: macos
```

Name the `-scheme` explicitly, keep DerivedData and result bundles under the
workspace (for example `.syrus/DerivedData` and `build/syrus/`), and never put
signing secrets in `.syrus.yml`. If the repository still relies on root
workflow validation, keep an executable root `grade:` entry with
`capabilities: {os: macos}` and use the nested file as project/target metadata.

With the bundled iOS plugin enabled, prefer the typed `xcodebuild` and `swiftpm`
graders. For typed grader fields, SwiftPM and Xcode package resolution, and
proposal placement examples, see the
[iOS plugin guide](../../plugins/ios/docs/syrus_docs/ios.md). For worker, Xcode,
simulator, signing, and Keychain diagnosis, see
[iOS and macOS compute](../../docs/engineering/operations/ios-compute.md).

### scripts

`scripts:` is optional metadata for repository-owned commands that humans or
agents may run through Syrus. It is not a secret store and it does not grant
access by itself. It names a script, the shell command, whether an agent may
invoke it from a Job/chat-assisted runtime, and the credential handles that
the script expects to receive through the bundled `credential_store` CLI
wrappers.

```yaml
scripts:
  deploy:
    run: ./deploy.sh
    description: Deploy the Home Assistant appliance.
    allow_agent_invocation: true
    credentials:
      - name: ssh
        credential: homeassistant-ssh
        type: ssh_private_key
        wrapper: ssh-agent
        purpose: deploy
        tool: credential.ssh-agent
        target:
          host: ha.example.com
```

`credential` is a high-level handle such as a credential id or unique name, not
payload material. Syrus rejects declarations whose handle or safe target values
look like plaintext secrets. The actual payload still lives in the
`credential_store` plugin, encrypted and scoped to a user, repository, team, or
instance. The broker enforces scope, allowed surface, allowed tool, type,
target constraints, expiry, and revocation every time the wrapper requests a
lease.

Supported wrappers are:

- `ssh-agent` — use with `type: ssh_private_key`; the CLI command is
  `syrus credential ssh-agent --credential <handle> -- <script>`.
- `exec` — use for non-SSH credentials; set `env:` when the script should
  receive an environment variable or file path from
  `syrus credential exec --env-var` / `--file-env`.

`allow_agent_invocation: true` is repository policy metadata only. An agent may
invoke the wrapper when the current Job/chat runtime is already authorized for
the repository and credential, the command matches the declared script intent,
and the credential's own allowed surfaces/tools/targets permit the request.
When it is omitted or false, agents should ask an operator to run the script or
file a follow-up that adds explicit policy before attempting it.

## prepare

Shell commands Syrus runs before handing off to the agent. Each command runs in the cloned workspace in order.

```yaml
prepare:
  - bundle install
  - npm ci
```

Use `prepare: []` or `prepare: false` to opt out entirely. If `.syrus.yml` is absent, Syrus auto-detects a single setup command from lockfiles in this priority order: `Gemfile` → `yarn.lock` → `pnpm-lock.yaml` → `package-lock.json` → `package.json`. Auto-detected commands soft-fail (warning + agent still runs); explicit `.syrus.yml` commands hard-fail and abort the chain.

A failed command is run once more before it counts. When it still fails, Syrus reads that command's own exit status and output to decide whether the step is worth retrying:

- **Retried** (within the normal retry budget): the package registry or network failed — connection resets, DNS failures, TLS errors, registry 5xx responses, fetch timeouts — or the command ran past its time limit.
- **Moved to another worker**: the worker is missing something the install needs — a system library or header a native extension links against, or an executable the command calls (`command not found`). The change is not at fault, so the step does not fail, is never handed to a repair agent, and is not charged against the change: the worker is marked as unable to run this repository's setup and the step reruns on another worker. When no live worker has what is needed, the step waits on `no_capable_worker` with the reason `worker_environment_check_failed` (the same hold a failed worker environment check produces; see the multi-worker docs), naming the missing library or tool, until a provisioned worker is available. The mark lapses after a few hours, when that worker restarts, when its environment check for the same thing passes, or when the same setup succeeds there.
- **Not retried**: the install itself cannot succeed as configured — a native extension whose own source fails to compile, a manifest and lockfile that do not resolve, a script the repository references but does not contain, or any other failure with no sign of a network or worker problem. The failure names the command and, when the output says, the package involved.

The same rules apply to the dependency install a grader runs in its own checkout: a worker-environment failure there reruns the grader on another worker and never counts as a red grader.

Set `Repository#prepare_enabled` to false in the admin UI to disable the prepare step for all workflows on a repo. Add the `syrus-skip-prepare` label to an issue to skip it for that Job only.

In the root `.syrus.yml`, `prepare:` remains the automatic baseline setup for
the workflow workspace. A nested `.syrus.yml` `prepare:` block compiles into a
project-scoped prepare target such as `//apps/web:prepare`; it is not an
unconditional replacement for root prepare. Project-specific prepare targets
run when a selected grader or builder depends on them, and implementation
agents may also run one explicitly with `run_target_prepare` when a
project-specific environment is needed. Nested prepare targets run from their
own project directory and are expected to be idempotent setup, not commands
that mutate tracked source.

## hooks.post_checkout

Commands run by the `syrus checkout` CLI on the operator's local machine after checking out a branch. These do **not** run in the agent sandbox. Root hooks always run; nested `.syrus.yml` hooks run when the checked-out Job or branch diff touches that project directory, falling back to all discovered project hooks when the CLI cannot compute the diff.

A hook runs without asking only if the same command is in the same `.syrus.yml` on the Job's base branch. A hook the Job's branch added or changed is shown and asked about, and skipped without a terminal unless `--hooks` is passed. Hooks run only for issue, direct and cron Jobs, so an agent cannot get new code run on a reviewer's machine by adding a hook to the branch it writes.

```yaml
hooks:
  post_checkout:
    - bin/setup-local
```

## review_notes

`review_notes:` customizes the bundled Review Notes pass with repository-owned
policy. It does not force the agent to create notes; the agent should still
submit an empty `notes: []` result when no changed ranges deserve attention.

```yaml
review_notes:
  criteria:
    - Surface new or changed shared services, workflow adapters, state/lifecycle logic, retry/fallback behavior, MCP/tool contracts, persisted artifact/provenance choices, and diff-version resolution paths.
  low_signal:
    - Do not spend notes on ordinary test bodies, fixture churn, snapshots, or mechanical formatting unless they create or alter a testing framework, shared test harness, coverage boundary, or risk model.
```

`criteria` is a positive list of high-signal interests. `low_signal` is ignore
or de-prioritization guidance. Both keys are optional arrays of strings. Blank
entries are dropped; non-array values and non-string entries fail parsing.

Root `.syrus.yml` Review Notes policy applies repo-wide. Nested `.syrus.yml`
policy applies only when the final diff review version touches that project
directory. When a diff spans multiple affected projects, Syrus de-duplicates
and merges the root policy plus every affected nested project's policy instead
of choosing one project.

## preview

Preview commands tell Syrus how to boot an app for the Job detail Preview
action and browser-based visual review. Syrus assigns `$PORT` dynamically and
proxies traffic through the Syrus preview host.

```yaml
preview:
  setup:
    - bundle install
    - npm ci
  seed: bin/rails db:prepare db:seed
  start: bin/rails server -p $PORT -b 0.0.0.0 -e development
  health_check: /up
  health_check_timeout_seconds: 120
  logs:
    - log/development.log
```

In monorepos, `preview:` can live in the root `.syrus.yml` or in a nested
project `.syrus.yml`. A nested block is scoped to that project and runs from
the nested directory. Job previews are filtered to previewable projects touched
by the Job diff: one match starts directly, multiple matches show a project
selector, and zero matches show a no-preview message. Root-only repositories
keep the legacy root preview behavior.

`health_check_timeout_seconds` tunes how long workflow-agent `start_preview`
waits for the spawned preview server's health check before timing out. Omit it
to keep the historical 60-second workflow default. Timeout responses include
the effective timeout, health-check URL/path, selected project id when present,
a redacted command summary, the startup stdout/stderr path, configured app log
paths, and a short recent output tail.

## grade

Graders validate the agent's work. Framework graders should use plugin-defined
`type:` entries so Syrus can synthesize full, focused, CI, coverage, and
base-revision retry behavior from one declaration. Repository-specific checks
can still use explicit shell `run:` commands. All required graders must pass
before the workflow succeeds.

If `.syrus.yml` is absent or has no `grade:` block, grading is a no-op. If a
`grade:` block is present but malformed, grading fails before running checks
instead of silently treating the repository as having no graders.

```yaml
grade:
  max_iterations: 5
  failures: strict
  steps:
    - type: rspec
      failures: allow_inherited
      description: Run the Ruby test suite
      when_files_changed:
        - "app/**/*.rb"
        - "lib/**/*.rb"
        - "spec/**/*.rb"
      required: true
      timeout_minutes: 15
    - type: vitest
      coverage: true
      typecheck: true
      when_files_changed:
        - "src/**/*.ts"
        - "src/**/*.tsx"
        - "test/**/*.ts"
        - "test/**/*.tsx"
      timeout_minutes: 10
    - name: website-build
      run: npm --prefix website run build
      when_files_changed:
        - "website/**"
        - "docs/**"
```

The short form (array) uses instance-wide `AppSetting.grade_max_iterations`:

```yaml
grade:
  - type: rspec
```

A `grade:` block in a nested `.syrus.yml` declares grader targets for that
project. Its `when_files_changed` globs are resolved relative to the declaring
directory when the graph is compiled, so `src/**` in `apps/web/.syrus.yml`
means `apps/web/src/**` in repository terms. Root graders keep their legacy
repository-wide command directory and selector behavior.

Each legacy grader compiles into a target named `//package:grade/name`
(`//:grade/rspec` at the root, `//apps/web:grade/typecheck` in
`apps/web/.syrus.yml`). The current workflow grader fanout still materializes
the root grade plan for normal validation, while using TargetGraph metadata to
explain and optimize affected root graders. Nested grader targets are therefore
visible to graph tooling and dependency analysis before every workflow path has
a nested-grader execution policy. `deps:` or `dependencies:` on a grader may
point at explicit targets in the same package with `:name` or elsewhere with
an absolute label such as `//shared:api-schema`. Transitive prepare
dependencies for materialized graders run before the grader and are reused at
most once per workflow workspace.

### grade step fields

| Field | Required | Default | Notes |
|---|---|---|---|
| `type` | no | `custom` when `run` is present | Plugin-defined grader type, for example `rspec`; `custom` keeps the shell-command form |
| `name` | yes for custom | — | Alphanumeric + hyphens; must be unique. Stable machine identity used in target labels (`//package:grade/name`) and elsewhere -- never shown to operators as-is |
| `display_name` | no | synthesized from `name` | Operator-facing UI label for a custom grader. Plugin-defined grader types (`type: rspec`, `type: vitest`, ...) synthesize a mode-aware default (`RSpec`, `RSpec (focused)`, `RSpec (CI)`) that this overrides; a grader in a nested project also gets its owning project's `project.label` prefixed automatically (e.g. `rails plugin: RSpec (focused)`) |
| `run` | yes for custom | — | Shell command |
| `phases` | no | `review`, `landing`, `ci` | Phase or phases where this grader runs |
| `ci` | no | — | Legacy alternate command; expanded into a `<name>-ci` grader in the `ci` phase |
| `description` | no | — | Human-readable label |
| `required` | no | `true` | Non-required failures warn but don't block |
| `fail_fast` | no | `false` | `true`, or a phase or list of phases. In those phases a genuine test failure of this required grader stops the rest of its grading round instead of waiting for it. See [fail_fast](#fail_fast) |
| `technically_overridable` | no | `false` | Allows an authorized exact-evidence override of a reproducible test failure. Infrastructure failures remain non-overridable; the failed result and output remain recorded and never become reusable passing evidence. |
| `timeout_minutes` | no | 15 | Clamped to 150 max. A grader that prints nothing is also stopped early: after half its timeout, capped at 20 minutes and never under 10 (see "Silent and stalled graders" below) |
| `<mode>_timeout_minutes` / `timeouts` | no | `timeout_minutes` | Plugin-defined graders can override generated `full`, `focused`, or `ci` grader timeouts |
| `<mode>_display_name` / `display_names` | no | mode-aware default | Plugin-defined graders can override one generated mode's display name without changing `display_name`, which applies to every generated mode |
| `tags` / `<mode>_include_tags` / `<mode>_exclude_tags` | no | plugin-defined | Plugin-defined test graders can add RSpec/Vitest tag filters per generated mode |
| `parallel_rspec` | no | `false` | RSpec-only; opt into `parallel_rspec` command generation for selected RSpec modes |
| `when_files_changed` | no | — | Array of glob patterns; grader is skipped at fanout time if none of the PR's changed files match |
| `metadata.always_rerun` | no | `false` | Set to `true` when a grader must run after every code-changing landing repair even if its declared inputs and dependency closure are unchanged |
| `junit_output` | no | — | Path to JUnit XML produced by the command; enables per-test result ingestion |
| `failures` | no | `grade.failures` or `strict` | `strict` or `allow_inherited` |
| `base_retry` | no | cache-only | Focused command or strategy for base-revision retry |
| `capabilities` | no | — | Execution requirement for this grader target; only `os` is permitted |
| `resources` | no | serial (one core) | What the grader can productively use: `cpu`, `cpu_min`, `memory`. See [resources](#resources) |

There are two grader declaration families:

```yaml
# Plugin-defined: the language/framework plugin owns concrete commands,
# phase splits, focused-test behavior, and BRR defaults.
grade:
  - type: rspec
```

```yaml
# Plugin-defined Minitest grader. The Ruby plugin chooses `bin/rails test`,
# `bundle exec rake test`, or `bundle exec ruby -Itest test` at runtime.
grade:
  - type: minitest
```

```yaml
# Custom: a concrete shell command. `type: custom` is optional when `run:` is
# present, but allowed for clarity.
grade:
  - type: custom
    name: schema-check
    run: bin/check-schema
    failures: allow_inherited
    base_retry:
      strategy: full_command
```

Plugin-defined graders may expand to more than one concrete grader. The Ruby
plugin's `type: rspec` expands to landing, focused-review, and CI RSpec
graders; `type: minitest` does the same for conventional Minitest projects.
The JavaScript plugin's `type: vitest` does the same for Vitest and can
optionally run typecheck and coverage. A plugin-owned grader must not also set
`run:`; use `type: custom` for repository-specific shell commands.
Typed grader defaults are framework-generic and relative to the project root.
For example, `type: rspec` runs the project's `spec` directory and watches
Ruby files plus common Ruby project metadata by default. `type: minitest`
runs the project's `test` directory, watches Ruby files plus common Ruby
project metadata, and uses `bin/rails test`, `bundle exec rake test`, or
`bundle exec ruby -Itest` depending on the project files present at runtime.
Set `command`, `focused_command`, `ci_command`, or `paths` when a Minitest
project needs a repository-specific wrapper. `type: vitest` watches
JavaScript/TypeScript files plus common package/Vite/TypeScript metadata by
default, and runs existing project-local unit-test roots such as `app/frontend`,
`src`, `test`, `tests`, and `__tests__`. Use `paths:` on a Vitest grader when
full/CI discovery must be narrower or broader than those defaults. Use
`when_files_changed` only to narrow or widen that framework default for this
particular project. Do not make a root grader cover unrelated plugin or
subproject paths; give those projects their own `.syrus.yml` and graders.

`type: rspec` supports tag filters without a wrapper script. By default, the
full landing and focused review graders exclude `ci_only`; the CI grader
inherits `RUN_CI_ONLY_SPECS=true` and may include any tags you configure.
Repair-loop fail-fast checks use the same environment and tag filters as the
grader mode they precede. If supplied files produce zero examples, the check
fails instead of treating the filtered run as a pass.

```yaml
grade:
  - type: rspec
    tags:
      ci:
        include: [ci_only]
```

Set `focused_always_include` on a `type: rspec` grader to add spec paths to
every focused review run, on top of the specs selected from the changed files.
Use it for specs that guard repository-wide rules, such as architecture or
documentation checks, which fail on changes that no changed-file selection
would pick them for. Paths that do not exist are ignored. When no spec covers
the changed files, the focused run executes only these paths instead of
skipping.

```yaml
grade:
  - type: rspec
    focused_always_include:
      - spec/architecture/
```

Set `focused_exclude` on a `type: rspec` grader to keep spec paths out of the
focused review run even when the changed files select them. Use it for a slow
spec file that another review grader already runs with a budget sized for it:
RSpec parallelism splits work by file, so a single file that takes longer than
`focused_timeout_minutes` would time the focused grader out on every attempt.
A path ending in `/` excludes everything under it. The grader log names each
excluded file, and the full RSpec graders still run them before landing. When
every selected spec is excluded, the focused run behaves as if no spec covered
the change: it runs only `focused_always_include` paths, or skips.

```yaml
grade:
  - type: rspec
    focused_exclude:
      - spec/services/simulation/scenario_runner_spec.rb
```

Set `exclude_paths` on a `type: rspec` grader to leave spec paths to another
grader of the same rounds. Every mode skips them: the full, focused, and CI
runs, each CI shard, and the serial passes. Pair it with a grader that sets
`fixed_full_path: true` and lists the same paths under `paths:`, which runs
exactly those paths once per round in each phase it runs in. Repository-wide
consistency specs are the case for it: they can then [fail fast](#fail_fast)
instead of waiting inside the suite. Each entry is a plain path, a directory
(the trailing `/` is optional) or a spec file. An entry may not overlap
`focused_always_include` or `parallel_rspec.serial_paths`, and may not contain
a path the grader is configured to run by name, which RSpec would run anyway.

A `fixed_full_path` grader uses the full suite's tag policy, which leaves out
CI-tag examples. Set `include_ci_tags: true` on one that also sets
`tags.ci.include` to run its paths' CI-tag examples too, the way the combined
CI pass does: with `RUN_CI_ONLY_SPECS=true` and no tag filter. Without it,
CI-tag examples under paths the suite leaves out would run nowhere.

```yaml
grade:
  - type: rspec
    name: rspec-consistency
    fixed_full_path: true
    paths:
      - spec/architecture/
      - spec/docs/
    tags:
      ci:
        include: [ci_only]
    include_ci_tags: true
    fail_fast: [landing]
  - type: rspec
    tags:
      ci:
        include: [ci_only]
    exclude_paths:
      - spec/architecture/
      - spec/docs/
```

### Silent and stalled graders

A grader that prints nothing for half its `timeout_minutes` — capped at 20
minutes, never under 10 — is stopped and fails as a silent timeout. Halfway
there (at most 10 minutes in), Syrus writes a stall report into the grader
log first:

- a snapshot of the grader's process tree: each process's state, CPU and
  wakeup rate, what it is waiting on, and its open files, so a spinning test
  process looks different from one blocked on a pipe or a child;
- a stack dump from each process that supports one. Language plugins provide
  this without changes to your repository; the Ruby plugin dumps every
  thread's backtrace and the RSpec example that is running.

Neither part counts as output, so the report never postpones the silent
timeout. Graders run through a container execution backend get neither.

RSpec suites can also fail a single hung example instead of waiting for the
whole grader to go silent: set `SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS` in the
grader command's environment (for example `SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS=600 bin/rspec`).
An example that runs longer fails with `SyrusStallDump::ExampleTimeout`, and
its backtrace is the line it was stuck on.
`parallel_rspec` is opt-in because repositories differ in database setup and
result-shard merging. A repository can ask the Ruby plugin to use
`parallel_rspec` for selected RSpec modes (`full`, `focused`, `ci`) and, when
needed, provide a worker command that writes per-worker JSON/JUnit artifacts.
`parallel_rspec.processes` is a ceiling, not a reservation: Syrus passes each
grader its current share of the worker container's cgroup CPU budget and the
plugin uses the smaller value. Without an explicit `processes`, Syrus's
application-provided budget is authoritative; when the generated command is
run outside Syrus it falls back to the machine's reported processor count.
The generated command resolves that process count before its configured
`prepare_command` and passes it as `PARALLEL_TEST_PROCESSORS`, so database
preparation tools create every worker database that the subsequent RSpec run
can select.
Those RSpec modes are generated command variants; they are separate from
workflow `phases`, which decide when each generated grader runs. If CI tags are
configured and the CI mode is parallelized, Syrus runs the normal fast pass in
parallel and then runs the configured CI-tag pass serially before merging the
JUnit shards.

Set `parallel_rspec.serial_paths` to parallelize the CI-tag examples too. The
CI grader then runs every example -- CI-tag ones included -- in the parallel
pass, where each worker has its own database, except files under the listed
paths, which run afterwards in one serial pass. List only what genuinely
cannot share a run: specs that change the schema in-process, specs that commit
outside a transaction, or specs that drive shared external processes. A large
serial CI-tag pass is often the longest part of the CI grader, so this can
shorten it considerably.

```yaml
    parallel_rspec:
      rspec_modes: [full, focused, ci]
      serial_paths:
        - spec/migrations/
        - spec/models/concurrency_spec.rb
```

```yaml
grade:
  - type: rspec
    parallel_rspec:
      enabled: true
      rspec_modes: [full, focused, ci]
      group_by: runtime
      allowed_missing: 100
      unknown_runtime: 0.1
      exec_args: bin/rspec-worker
      prepare_command: bundle exec rake parallel:prepare
```

Set `parallel_rspec.shards` to split the CI grader across workers. With
`shards: 4`, the CI grader becomes four graders, `rspec-ci-1-of-4` through
`rspec-ci-4-of-4`. Each one runs a disjoint slice of the spec files, so the
slices run on different workers at the same time instead of the whole suite
running on one. Each shard still uses `parallel_rspec` across its own worker's
CPUs. Syrus splits the files by their recorded runtimes so the shards finish
at about the same time: every shard of one grading round reads the same
runtime profile, captured once for that round from recent test results, and
computes the same split from it. A file with no recorded runtime (new, or
just split out of a longer one) is estimated at the average recorded runtime
of the files in its directory, or the nearest parent directory that has any,
and the shard gives `parallel_rspec` the same estimate, so such files spread
across shards and processes like the rest. Without any runtime history the
split is by file size alone. A spec file always runs in one process, so a file
that takes longer than a shard's share of work per process sets that shard's
duration however the rest is split: split such a file into several smaller
ones. The `serial_paths` pass runs once, in the last
shard. Each shard is a required grader in its own right; any one failing fails
the CI suite, and each shard supersedes the plain RSpec grader in landing the
same way the unsharded CI grader does.

Set `parallel_rspec.serial_shard: true` to run the `serial_paths` pass as a
grader of its own, `rspec-ci-serial`, beside the shards instead of after the
last shard's parallel pass. That keeps the last shard from being the slowest
CI grader whenever the serial paths take a while. The serial grader is
required and supersedes the plain RSpec grader like the shards do.

Set `parallel_rspec.shard_cpu_min: N` to keep shards from starting narrow. The
shards are split to take equal work, so the round waits for whichever shard
got the fewest CPUs; with a minimum, a worker that can only give a shard fewer
than N CPUs (it is too small, already running other whole-worker graders, or
short of memory for N test processes) passes it to another worker. After about
ten minutes of waiting a shard starts wherever it can, so a busy fleet makes
shards slower rather than stuck. The default minimum is 2.

Sharding needs the combined CI pass: `serial_paths`, CI tags, and `exec_args`
must be set, and Syrus rejects `shards` on any other CI shape. Shards run
without coverage, because coverage cannot be merged across workers.

```yaml
    parallel_rspec:
      rspec_modes: [full, focused, ci]
      exec_args: bin/rspec-worker
      serial_paths:
        - spec/migrations/
      shards: 4
```

`parallel_rspec.group_by` passes `--group-by` through to `parallel_rspec`.
Use `runtime` when large suites have uneven spec-file costs. Syrus asks enabled
grader input materializers to write a `parallel_tests` runtime log into the
grader workspace before the command starts; if none is produced, the Ruby
grader falls back to `--group-by filesize` and says so. It does not fall back
to `parallel_tests`' own default, which balances by file count. File size needs
no recorded state and is a better fallback proxy for runtime. Runtime logs use
the `path/to/spec.rb:seconds` format that `parallel_tests` writes. When the log
is partial, `parallel_rspec.allowed_missing` and
`parallel_rspec.unknown_runtime` pass through to `parallel_tests` so known
expensive files can still drive the split while unmeasured files get a
conservative default.

Custom `run:` commands are executed as-is.

### phases

`phases` declares where a grader runs:

- `review` — implementation/feedback validation before operator approval.
- `landing` — final landing validation after approval.
- `ci` — CI-failure repair and main-branch health grading.
- `unland` — fast validation of a proposed revert tree before an unland can
  proceed. It is an explicit opt-in and is not part of the default phases.

Use cheap structural checks in `review`. Put expensive full-suite checks in
`landing` so Syrus does not spend minutes grading work before a human review.
Put CI-only checks in a separate `ci` phase grader.

Keep `unland` incident-response-oriented: target a few minutes of wall-clock
latency and use structural checks, boot smokes, and focused typed graders rather
than full test suites, coverage, browser tests, fresh-database preparation, or
image builds. Typed RSpec, Minitest, and Vitest graders map `unland` to their
focused commands, with the same file filters, required/optional policy,
capabilities, timeouts, and cache behavior as their other generated modes.

An unland pass is never allowed to mean “nothing ran.” After
`when_files_changed` filtering, at least one required grader must be selected or
the validation reports a configuration-unavailable failure. Repositories should
therefore configure a required unconditional smoke grader in `unland`, then add
file-filtered checks for relevant surfaces:

```yaml
grade:
  - name: boot-smoke
    run: bin/check-eager-load
    phases: [unland]
    required: true

  - name: frontend-typecheck
    run: npm run typecheck
    phases: [unland]
    required: true
    when_files_changed: ["app/frontend/**/*"]
```

```yaml
grade:
  - name: eager-load
    run: bin/check-eager-load
    phases: [review, landing, ci]

  - type: rspec
    failures: allow_inherited

  - type: vitest
    coverage: true
    typecheck: true
    paths:
      - "src"
      - "app/frontend"
```

Use CI-only specs for checks that are too slow, too environmental, or too broad
for the normal Syrus grader loop but still important in GitHub Actions. They
should run during `ci_failure` workflows so the agent can verify that a CI
failure is actually fixed. Main-grader workflows also use the `ci` phase so
main-branch health reflects the GitHub CI suite.

### fail_fast

Every grader of a grading round starts at once, and the round's verdict waits
for all of them. A round that fails on a quick check in its first minutes still
waits for its slowest grader before the repair can start. Set `fail_fast` on a
required grader whose failure is common and decisive to end the round as soon
as it fails:

```yaml
grade:
  - type: rspec
    name: rspec-consistency
    fixed_full_path: true
    paths: [spec/architecture/]
    fail_fast: [landing]
```

`fail_fast: true` applies in every phase the grader runs in; a phase or a list
of phases applies in those only. Naming a phase the grader does not run in is a
configuration error. For a typed grader that expands into one grader per
phase, only the generated graders that run in a listed phase fail fast.

In a phase where it applies:

- The grader is admitted ahead of the round's other graders, so it does not
  queue behind them.
- When it fails with a genuine test failure, the round's other unfinished
  graders are stopped: queued ones never start, and running ones are cancelled
  and their processes stopped within seconds. A genuine test failure means the
  command exited non-zero with output, and neither the base-revision retry nor
  the known-flaky record accepted it. Other `fail_fast` graders of the round
  are left to finish.
- The round then fails on this grader and goes to repair as usual. The stopped
  graders run again in the next round; only a passing grader carries its result
  forward.
- A timeout, a lost worker, or a failure of an optional grader stops nothing.
- If a round's failure is accepted after the grader stopped it, for example as
  inherited from the base branch, the stopped graders made that round
  inconclusive and it is graded again. The grader then stops no further rounds
  of that workflow.

The cost is the stopped graders' results: a round that fails fast reports only
this grader's failures, so another failure elsewhere surfaces one round later.
Fail fast in `landing`, where a waiting round holds the landing slot. Leave
`review` and `ci` rounds, whose results feed the repair and main-branch health,
to wait for every grader. A workflow that runs its graders one after another
rather than all at once has nothing to stop, and `fail_fast` changes nothing
there.

### ci (legacy)

`ci` is still parsed for older custom configs. It expands into a separate
`<name>-ci` grader whose only phase is `ci`, and the original `run` grader is
removed from the `ci` phase. New framework configs should prefer typed grader
plugins; new custom configs should declare an explicit `*-ci` grader with
`phases: [ci]`.

### failures

`failures` controls whether a required grader may pass when Syrus can prove the
same failure is inherited from the base revision. It can be set at `grade:`
level as the default for all steps, and overridden per step:

```yaml
grade:
  failures: strict
  steps:
    - type: rspec
      failures: allow_inherited
    - name: eager-load
      run: bin/check-eager-load
      failures: strict
```

`metadata: { landing_parity: false }` keeps a required CI-phase grader out of
landing validation, which otherwise runs every required CI-phase grader before
merge (see the landing queue docs). Use it for a suite too slow or too
unreliable to gate landings on; main grading still runs it.

```yaml
grade:
  - name: e2e
    run: bin/test-e2e
    phases: [ci]
    metadata:
      landing_parity: false
```

`metadata: { preflight_mutates_source: true }` marks a grader that rewrites
tracked source files, such as a formatter run in fix mode. In a main-branch
repair's preflight, such a grader runs in the repair's own checkout so its edits
reach the implementing agent; every other preflight grader runs from an
immutable snapshot of the source, in parallel when distributed grading is on.

`strict` is the default and means any required failure blocks the workflow.
`allow_inherited` lets Syrus compare the candidate failure with failed
base-revision evidence. A JUnit grader that opts into `base_retry` parses its
failed test identities, then runs only those tests against the base revision as
the grader's final action. The grader therefore finishes with its conclusive
outcome immediately: inherited or known-flaky failures become a warning, while
newly introduced failures remain failed. The collector consumes that recorded
outcome; it does not launch a separate retry after the grader has finished.
The base comparison reads only results the base run itself wrote; when it
writes none, the comparison is unavailable and the failure stands. A failure is
never treated as inherited when the latest conclusive record for that base
commit (that grader's own result, or main-branch health) shows the grader
passing there.
Without `base_retry`, `allow_inherited` uses cached base evidence and normalized
output fingerprints only. Use `strict` for catastrophic or invariant checks
where a failure should never be ignored, such as eager-load or production boot
checks.

`allow_inherited` requires per-test results. A full-command retry can establish
that the base is red and route it to main-branch repair, but cannot establish
that the candidate failed the same tests; its failure is never accepted as
inherited. Use a typed grader, JUnit output, and a focused retry strategy when
the workflow should accept matching base-test failures.

A custom (`type: custom` or bare `run:`) grader has no framework plugin to
compare structured failed-test identities. Syrus defaults a bare
`allow_inherited` custom grader to
`base_retry: { strategy: full_command }`; this records whether the base is red
for repair routing but does not accept the candidate failure. An
explicit `base_retry:` key, including `base_retry: false` to opt out, always
overrides the default. Plugin-defined graders (`type: rspec`, `type: vitest`, ...)
are unaffected; they already set their own `base_retry` strategy when they can.

`base_retry` runs from a temporary worktree checked out at the base SHA:

```yaml
grade:
  - type: rspec
    failures: allow_inherited
```

Supported forms:

- `strategy: files_as_args` appends the shell-quoted unique failed test files
  to the grader's `run` command. Use this only for wrappers that really forward
  positional file arguments to the test runner.
- `strategy: plugin` asks a language/framework plugin to synthesize the focused
  command. Plugin-defined graders such as `type: rspec` set this automatically
  when they can provide a deterministic focused command. For custom graders,
  prefer `files_as_args` or an explicit `command:` template unless the command
  follows the plugin's ordinary framework conventions. Ruby provides this for
  ordinary RSpec projects; JavaScript provides it for Vitest tests.
- `strategy: full_command` reruns the grader's full `run` command at the base
  revision and records its normalized failure output. Because it has no
  per-test identity, a base failure is not accepted as inherited.
- `command: bin/test-individual {files}` uses an explicit command template.
  `{files}` expands to the shell-quoted unique failed test files and
  `{failed_count}` expands to the number of failed cases. A string
  `base_retry: ...` is accepted as legacy shorthand for this command form.

### Recommended test setup

For repositories with common framework test suites, prefer typed plugin graders
over repository wrapper scripts. The plugin owns result artifacts, focused
selection, coverage toggles, CI phase behavior, and base-revision retry:

```yaml
grade:
  - type: rspec
    failures: allow_inherited

  - type: vitest
    coverage: true
    typecheck: true
```

Use custom `run:` graders for checks that are genuinely repository-specific:
schema validators, release artifact builds, generated-file consistency checks,
or project-specific smoke tests. If a common language/framework plugin lacks a
capability, add it to the plugin so other repositories inherit it.

Keep the normal grader suite fast enough for repeated agent use. A useful target is under 30 seconds for the primary pass/fail suite. If tests are slow because they create real repositories, spawn shells, hit network services, exercise large filesystem trees, or boot full integrations, first try to replace that cost with fakes, dependency injection, fixtures, or narrower unit coverage. Mark tests CI-only only when the real integration behavior is important and cannot reasonably be made fast.

### resources

`resources` declares what a grader can productively use, so a test runner can
size its own parallelism instead of Syrus guessing. All three keys are optional:

| Key | Default | Meaning |
|---|---|---|
| `cpu` | `1` | Cores the grader can use. A positive integer, or `all` to scale with whatever it is granted |
| `cpu_min` | `1` | Below this width, parallelism buys nothing. Advisory today |
| `memory` | — | Working set at full width. A byte count or a size like `6GB`, `512MB`, `1.5g` |

```yaml
grade:
  - name: rspec
    run: bin/rspec
    resources:
      cpu: all
      cpu_min: 2
      memory: 6GB
  - name: rubocop
    run: bin/rubocop
    # no resources → assumed serial, claims one core
```

A declared `memory` is also what host admission books for the grader from the
moment it is admitted until its processes have grown into it: a worker does not
start another grader whose reservation, added to what it has already booked and
measured, would leave it less than 2 GB free, and a distributed grader is moved
to a worker with room instead. A grader alone on a worker is never refused for
its own size, a declaration is capped at three quarters of the worker's memory
limit, and a grader that has waited ten minutes starts as soon as the worker's
existing bookings leave room. An undeclared grader books about 750 MB per core
it is placed for. Declare `memory` for graders that start servers or browsers,
whose memory is easy to under-count, so a burst of them is spread across
workers instead of all starting on one.

A CPU request is a claim about the work, not a reservation. At spawn time Syrus
resolves it against the worker's capacity and what concurrent graders already
claim: a grader that declares nothing is assumed serial and charged one core,
so a `cpu: all` grader receives everything the declared and undeclared peers
leave behind, but never less than half the worker's capacity (or `cpu_min`):
the grant is fixed for the grader's whole run, and CPU contention only slows
processes down, so a grader that starts on a busy worker still runs in
parallel. Measured free memory (about 750 MB per parallel process) bounds the
grant. The resolved width reaches the command as
`SYRUS_PROCESS_PARALLELISM`, and a declared `memory` as
`SYRUS_MEMORY_LIMIT_BYTES`; a grader command should read those rather than
calling `nproc` itself, which on a container without a CPU quota reports the
whole node.

Declared cores also decide where a grader starts. A worker whose claims would
leave fewer cores than a grader declared passes it to a worker that has them: a
`cpu: all` grader needs at least half the worker (or its `cpu_min`), and a
grader that declared a fixed `cpu` above one needs that many. A fixed-`cpu`
grader waits for such a worker for at most ten minutes and then starts where
it is. Declare the cores a grader keeps busy at once -- a browser suite runs an
app server, a browser and a test runner side by side -- so it is not placed on a
worker that only has room for one of them. Single-core graders are not placed
this way.

Plugin-defined grader types supply their own default — `type: rspec` asks for
`cpu: all` in modes where `parallel_rspec` is enabled and claims nothing in
serial modes; `type: vitest` asks for `cpu: all` (with `cpu_min: 2`) in every
mode and sizes `--maxWorkers` from the grant. An explicit `resources` block (or, for Vitest, `max_workers`
or `VITEST_MAX_WORKERS`) overrides that.

A resource request deliberately does **not** participate in the grader
fingerprint: it changes how fast a grader runs, never what it asserts, so
retuning parallelism does not invalidate a cached green grade or force a
re-grade on an otherwise clean rebase.

### when_files_changed

`when_files_changed` is an optional array of glob strings on any grader step. When set, Syrus computes the PR's changed files via `git diff --name-only <base>...HEAD` at fanout time and skips the grader if none of the changed files match any of the supplied patterns. An absent or empty list means the grader always runs.

```yaml
grade:
  - name: website-build
    run: npm --prefix website run build
    when_files_changed:
      - "website/**"
      - "docs/**"
  - name: rspec
    run: bin/rspec
    # no when_files_changed → always runs
```

Glob matching uses `File::FNM_DOTMATCH` so `*` and `**` cross directory separators — `website/**` matches any file under the `website/` directory at any depth, including dotfiles. If the git diff command fails (e.g. no commits on the branch yet), Syrus logs a warning, treats the changed-file list as empty, and skips any grader with `when_files_changed` set while still running graders without it.

If an Ecosystem provider implementing `affected_tests` (see `plugins.md`, "Autofix, audits, affected tests, and review criteria") can confidently analyze the diff, Syrus adds its reported files to the changed-file set before glob matching — this can only turn a would-be skip into a run (e.g. a grader whose glob only matches spec files still runs when a changed source file transitively affects one of those specs), never the reverse. No registered analyzer, a declining analyzer, or an analyzer error all behave identically to plain glob matching against the raw diff.

### grade.max_iterations

How many repair→check cycles Syrus attempts before failing the workflow. Range: 1–10. Defaults to `AppSetting.grade_max_iterations` (instance-wide default: 5).

### grade.rerun_only_failed

```yaml
grade:
  rerun_only_failed: true
  steps:
    - type: rspec
    - name: typecheck
      run: npm run typecheck
```

Boolean, **defaults to `true`**; only the mapping form can set
`grade.rerun_only_failed: false`. When `true`, the first grading iteration runs
every active grader. Later repair iterations carry forward a required grader's
earlier pass only while its inputs, dependencies, command, environment, and
policy still prove it. Landing retries also retain successful unrelated targets
across a code-changing repair: failed or inconclusive graders rerun, as do
graders whose source scope or dependency closure intersects the repair, or
whose scoped input files changed in the repair iteration for any reason,
including `format` and `generate` commits. A
repo-wide grader without a source scope is retained after a narrow repair when
its command, configuration, environment, and declared dependencies are
unchanged; set `metadata.always_rerun: true` to opt that grader out. Graders
whose `when_files_changed` glob newly matches always run. After an
infrastructure-only failure (lost worker, database interruption), unchanged
successful required graders are carried forward regardless of this setting and
only failed or inconclusive graders rerun.

## formatters

Configures the `format` step: a deterministic pass that runs after the agentic step (`implement`/`respond`) and before graders check, on every grader-retry iteration, so a style-only failure a formatter could fix for free doesn't cost the agent a turn.

```yaml
formatters:
  - command: bundle exec rubocop -a
    files: "**/*.rb"
  - command: npx prettier --write
    files:
      - "**/*.ts"
      - "**/*.tsx"
```

Each entry's `command` runs only when this iteration's diff (`git diff --name-only <base>...HEAD`) touches at least one file matching its `files` glob (same `File::FNM_DOTMATCH` semantics as a grader's `when_files_changed`); an entry whose glob matches nothing is skipped. `command` and `files` are both required.

Omitting `formatters:` entirely runs no formatting at all — this is the safe default. To opt into Syrus's plugin-provided defaults (RuboCop, ESLint/Prettier, gofmt, ruff/black — see the "Autofix, audits, affected tests, and review criteria" section of `plugins.md`), set `formatters: []` (an explicit blank array): each applicable plugin default then runs, gated on the plugin detecting its own config signal in the repo and on this iteration's diff being non-empty.

Set `formatters: false` (or `off`) to disable formatting altogether for this repository, including the plugin defaults. This is mostly redundant with omitting the key, but it lets an operator record the choice explicitly and is future-proofed against any later change to what "absent" means.

In `initial`/`retry`/`pr_comment`/`chat_feedback` workflows, the `format` step (like `generated` and the `grade`/grader check below) is only shown as a Step at all when it — or one of the other two — is actually configured. None of the three is configured by default, so a freshly onboarded repository's workflow view shows a bare implement/respond step with no grade loop. As soon as any one of `formatters:`, `generated:`, or `grade:` is set, the whole loop (the agent step, whichever of `format`/`generate` apply, and the grader check) appears together.

Nested `formatters:` entries compile into project-scoped formatter targets
(`//path:format/0`) with `files` globs resolved relative to the nested
directory. The current runtime `format` step still executes the legacy
configured formatters through the workflow's formatter path; graph nodes carry
project/dependency metadata for diagnostics and target-aware selection work.
Use `deps:` on formatter entries when the formatter's applicability should
include explicit dependency targets.

## generated

Configures the `generate` step: a deterministic codegen pass that runs immediately after `format`, using the same diff-scoped, every-iteration shape.

```yaml
generated:
  - command: buf generate
    sources: "proto/**/*.proto"
    generates:
      - "lib/proto/**/*.rb"
  - command: bin/rails db:schema:dump
    generates: "db/schema.rb"
    codegen_ignore: true
```

Each entry's `command` runs only when this iteration's diff touches its `sources` glob; an entry with no `sources` configured always runs. `generates` (the paths the command produces) is required and documents intent, but isn't itself diff-matched. Running the command and committing whatever it changes is the `regen == committed` check: if the regenerated output already matches what's committed, there's nothing to commit.

`codegen_ignore: true` marks an entry whose generator is non-deterministic across environments (e.g. `db:schema:dump`'s SQLite vs. MySQL output). The `generate` step skips these entries entirely — auto-committing their regenerated output would introduce environment-specific noise rather than fix anything; that invariant is meant to be validated by a grader, not by this step.

There is no plugin-provided default for codegen — it's inherently repo-specific (protobuf vs. GraphQL vs. Rails schema dump vary too much to guess) — so omitting `generated:` leaves the `generate` step a no-op. Set `generated: false` (or `off`) to disable it explicitly (equivalent to omitting it).

Nested `generated:` entries compile into project-scoped generator targets
(`//path:generate/0`). Their `sources` globs and `generates` artifact paths are
interpreted relative to the declaring directory, and `deps:` can link them to
explicit project or shared targets. As with formatters, the graph metadata is
available before every workflow has a fully project-aware generator execution
policy.

## adversarial_review

Enables an independent reviewer agent that critiques the implementation before graders run.

```yaml
adversarial_review:
  rounds: 2
  required: false
  criteria:
    - Verify all new endpoints enforce authentication
    - Check that database queries use parameterized inputs
```

`rounds` bounds the review loop. Range: 0–10. Rounds set here override the instance-wide `AppSetting.adversarial_review_rounds`. Set to `0` to disable. In every workflow that has this loop (`initial`, `retry`, `pr_comment`, `chat_feedback`, `external_pr_feedback`), `implement`/`respond` always runs once as a bare top-level step regardless of this setting; `rounds` then controls how many review opinions the loop that follows seeks (and, on each `needs_work` verdict, reacts to with a repair) — see [`adversarial_review.md`](adversarial_review.md) for the exact iteration shape.

`required` controls what happens when the review step cannot execute at all
(for example, a reviewer prompt that cannot fit in the provider context
window). The default is `false`: Syrus records a skipped review and a
WorkflowWarning, then continues. Set `required: true` to fail the workflow
instead. This does not change genuine review findings: a reviewer that runs
and returns `needs_work` still triggers the normal repair loop.

`criteria` is an optional array of strings directing the reviewer toward repository- or project-specific concerns. Root `.syrus.yml` criteria apply repo-wide by declaration scope, preserving legacy root-only behavior. Nested `.syrus.yml` files may also declare `adversarial_review.criteria`; Syrus adds those project criteria only when the diff under review touches that project directory. The reviewer prompt receives affected project metadata plus the de-duplicated union of relevant root and project criteria. Omitting `criteria` or supplying an empty array keeps existing behaviour. Blank entries are silently dropped.

## coworker_review

Explicitly enables an organizational-judgment gate backed only by coworkers
selected through provider-routing rules.

```yaml
coworker_review:
  enabled: true
  rounds: 2
  required: false
  criteria:
    - Check operational and product fit
```

The mapping is inert when absent or when `enabled` is false. `rounds` defaults
to 1 and must be between 1 and 10 when enabled; an explicitly disabled gate
may set it to 0. `required` defaults to false and controls
eligible transient reviewer failures; routing/configuration errors always
fail. Criteria follow the same root and affected-project scoping as the other
review gates. The gate runs after adversarial/security review and before visual
review and graders. A matching routing outcome must contain one or more valid
coworker targets; Syrus never falls back to an ordinary provider reviewer.
See the Coworkers plugin doc (`plugins/coworkers/docs/syrus_docs/coworker_review.md`).

## visual_review

Configures provider-neutral visual review through workflow-owned RuntimeSession
targets. Existing browser preview configuration remains supported.

```yaml
visual_review:
  enabled: true
  rounds: 2
  required: false
  when_files_changed:
    - "app/frontend/**/*"
    - "app/views/**/*"
  seed_notes: "Log in as demo@example.com / password to reach the dashboard."
  targets:
    - name: CLI dashboard
      provider: cli_tui
      launch: { command: "bin/dashboard" }
      build: { command: "bin/build-dashboard" }
      dimensions: { columns: 100, rows: 32 }
      review_notes: "Open the queue view and select a running Job."
      when_files_changed: ["cli/**", "app/tui/**"]
      captures: ["queue loaded", "job selected"]
```

`enabled` explicitly turns visual review on (`true`) or off (`false`) for this repository, overriding the always-on instance-wide default. When the block (or the `enabled` key within it) is omitted, no repository-level override is recorded and the always-on default applies instead — so a repository can set `rounds`, `when_files_changed`, or `seed_notes` without an omitted `enabled` forcing the feature off. See the Browser plugin's visual-review documentation for the full feature reference.

`rounds` controls how many visual-review passes run. Range: 0–10, defaults to `1`.

`required` controls what happens when visual review cannot execute at all
(for example, preview preparation or preview seeding fails). The default is
`false`: Syrus records the review as skipped, raises a WorkflowWarning, and
continues. Set `required: true` to fail the workflow instead. This does not
change genuine `needs_work` visual findings, which still trigger the normal
repair loop.

`when_files_changed` is an optional array of glob patterns; when present, visual review only runs when at least one changed file (relative to the default branch) matches one of the patterns. Uses the same glob semantics as a grader's `when_files_changed`. Omitting it runs visual review regardless of which files changed.

`seed_notes` is optional free text describing how to reach an authenticated or otherwise populated state in the preview app (e.g. demo credentials, a seed record to look for). It is read by the visual_review agent as a hint, not executed.

`targets` is an optional array. Each target requires a registered RuntimeSession
`provider` key and may set a display `name`, provider-specific `launch` and
`build` option maps, initial `dimensions`, reviewer-facing `review_notes`,
`when_files_changed` globs, and labeled `captures` expected as durable visual
evidence. `cli_tui` uses `columns` and `rows`. The iOS plugin’s `ios_simulator`
target accepts `build.project`, `build.scheme`, and `launch.args`. It requires
a connected Mac simulator relay. Use `runtime_capture_artifact` with a
`checkpoint_label` to save a PNG in the Job’s Visual review evidence. Targets
whose file rules do not match the branch-wide change set are not started. When
`targets` is omitted, affected `preview:` projects become backward-compatible
`browser` targets.

At startup Syrus validates the selected provider's advertised visual-review
capabilities. `cli_tui` must provide keyboard/stdin/pointer/resize input,
semantic screen inspection, and screenshot artifacts. Missing capabilities
produce a configuration error naming the missing capability tokens before a
reviewer is invoked.

For `cli_tui`, `build.command` and `launch.command` are written to the owned
terminal after its relay is ready. They run from the target workspace before
the reviewer receives control; interactive reviewer input still requires the
normal short-lived input lease.

A target may opt into repository-defined process variables with `environment`:

```yaml
environment:
  static:
    APP_MODE: visual-review
  command:
    argv: [bin/visual-review-env]
    inputs: [run_api_endpoint, run_api_credential]
    allow_output: [APP_URL, APP_INVOCATION_CONTEXT]
```

`static` is a literal mapping for non-secret scalar configuration. Syrus does
not expand it, read matching worker variables, or interpolate secrets. The
optional repository-owned `command.argv` is executed directly in the prepared
workspace (never through a shell) with only the named, registered inputs in a
private JSON object on stdin. Available inputs are `run_api_endpoint` and a
short-lived, Run-scoped `run_api_credential`.

The command writes UTF-8 `KEY=value` records. Only keys in `allow_output` reach
the reviewed process; ordinary undeclared keys are dropped. `allow_output`
filters command output only and does not govern `static`. Malformed records,
duplicate output keys, duplicate static/generated keys, unavailable inputs,
timeouts, nonzero exits, invalid encoding, NULs, and oversized streams fail
terminal coverage. Process-control and loader names such as `PATH`, `HOME`,
`BASH_ENV`, `ENV`, `LD_PRELOAD`, `RUBYOPT`, and `PYTHONPATH` are forbidden in
static declarations, allowlists, and all emitted output—even when an emitted
key would otherwise be dropped. Input and output values are resolved only in
memory at terminal startup and are never stored in session metadata, artifacts,
logs, transcripts, diagnostics, or workspace files.

Nested `.syrus.yml` files may declare `visual_review:` alongside `preview:`.
For project-aware visual review, Syrus first selects affected preview-capable
projects, then uses the affected projects' visual-review settings. When
multiple affected projects are relevant, their filters and seed notes are
combined for the reviewer. Root-only repositories keep the legacy root visual
review behavior.

## review_plan

Owned by the Review plan plugin: the bare boolean `review_plan: true` opts the
repository into a self-review comment after the PR opens. See `review_planning.md`.
While the plugin is disabled the key is ignored without an error.

## coverage

Owned by the Coverage plugin: `coverage:` configures the analysis of the coverage
reports graders produce, thresholds, and the PR comment. The full field
reference, the nested-project rules, and the on/off behavior live in
`coverage.md`. While the plugin is disabled the block is ignored without an
error.

Typed framework graders instrument their **review**-phase entry only, because
review is the only phase whose workflows run the coverage analysis. A typed
grader with `coverage: true` whose `phases` omit `review` runs uninstrumented.

The `vitest` grader declares `coverage/lcov.info` as its output. When the Vite
config points `coverage.reportsDirectory` somewhere else, name the real file
with `coverage_artifact:` (project-relative) or collection reports it absent:

```yaml
grade:
  - type: vitest
    coverage: true
    coverage_artifact: coverage/js/lcov.info
```

## deployment_stages

Configures the named deployment pipeline stages Syrus will track for this repository. Each stage maps to a git tag (or tag pattern) that advances as the merge commit propagates through your deployment pipeline.

```yaml
deployment_stages:
  - name: staging
    label: "On Staging"
    scope: repository
    tag: staging
  - name: production
    label: "In Production"
    tag: production
  - name: public
    label: "Released to Public"
    tag: release
  - name: canary
    label: "Canary"
    tag_pattern: "deploy-canary-*"
```

Omitting `deployment_stages` or supplying an empty array disables stage tracking for the repository.

Deployment stages are repository-scoped in v1. A root `.syrus.yml`
`deployment_stages:` block applies to landed Jobs in the repository as a whole,
even when the repository also has nested project `.syrus.yml` files. This keeps
the legacy behavior for root-only repositories and for project-aware monorepos:
Syrus still records one `JobDeploymentStageStatus` per Job and stage name, based
on whether the Job's `landed_sha` is contained in the configured stage tag.

Nested project `.syrus.yml` files must not declare their own
`deployment_stages:` yet. Future project-scoped stages will need an explicit
storage and polling model that records which project a stage belongs to. Until
that exists, `scope: project` and `project_id:` are rejected rather than being
silently ignored.

### deployment_stages fields

| Field | Required | Default | Notes |
|---|---|---|---|
| `name` | yes | — | Alphanumeric characters and underscores only; must be unique within the list |
| `label` | no | Titleized `name` | Display label shown in the UI |
| `scope` | no | `repository` | Only `repository` is accepted in v1 |
| `tag` | yes (or `tag_pattern`) | — | Exact git tag name (typically a moving tag) |
| `tag_pattern` | yes (or `tag`) | — | Glob pattern; Syrus finds the latest matching tag |

Each stage must specify exactly one of `tag` or `tag_pattern` — not both.

**`tag`** is for a single moving tag that your deployment pipeline advances (e.g. `staging` or `production`). Syrus checks whether the job's `landed_sha` is an ancestor of that tag's commit.

**`tag_pattern`** is a glob pattern (e.g. `deploy-staging-*`) when your pipeline pushes a new dated tag on each deploy. Syrus finds the most recent tag that matches and checks ancestry.

Repository-scoped stages can represent non-web release channels too, as long as
the pipeline advances a repository tag when a landed commit reaches that channel:

```yaml
deployment_stages:
  - name: ios_testflight
    label: "TestFlight"
    tag: ios-testflight
  - name: mobile_internal
    label: "Mobile Internal"
    tag: mobile-internal
  - name: desktop_public
    label: "Desktop Public Release"
    tag_pattern: "desktop-v*"
```

Every five minutes, Syrus checks configured deployment-stage tags for landed
Jobs. When a tag contains the merge commit, it records when the stage was first
reached and the observed tag revision.

Configured stages are shown on Job detail pages and as per-stage columns in the Epic detail jobs table. Epic rows show a reached timestamp for landed Jobs that have reached a stage, a pending marker for landed Jobs still waiting on a stage, and an empty marker for Jobs that have not landed yet.

## deploy

Configures a shell command Syrus can run to deploy this repository manually or,
with `mode: continuous`, after landing. See [`deploy.md`](deploy.md).

```yaml
deploy:
  mode: manual              # or continuous — default manual
  run: "bin/deploy"
  allow_unapproved: false
  min_interval_minutes: 15
  capabilities:
    os: macos
```

`deploy` is an **independent trigger mechanism** from `deployment_stages` above — it is not built on `deployment_stages`' read-only tag tracking. `deployment_stages` only observes an external pipeline's progress via git tags Syrus never writes; `deploy` actually invokes `run` to perform the deployment. A repository can configure either, both, or neither.

Omitting `deploy` entirely disables the feature for the repository — the same safe default `formatters:`/`generated:` use.

### deploy fields

| Field | Required | Default | Notes |
|---|---|---|---|
| `run` | yes | — | Shell command that performs the deploy |
| `mode` | no | `manual` | `manual` or `continuous` |
| `allow_unapproved` | no | `false` | Allow deploying a Job that hasn't been approved |
| `min_interval_minutes` | no | — | Positive integer; throttles auto-triggered continuous deploys and repository-level deploy requests (not the Job-level manual Deploy action) |
| `trigger` | no | `[syrus_landing]` | `syrus_landing`, `push`, or both: what starts a `continuous` deploy. `push` also deploys default-branch pushes made outside Syrus; see [`deploy.md`](deploy.md) |
| `timeout_minutes` | no | `15` | Positive integer; the deploy command is killed (recorded as `timed_out`) after this many minutes |
| `capabilities` | no | — | `os` only, same shape as `project.capabilities` (e.g. `capabilities: { os: macos }`). Places the deploy Workflow on a matching worker, overriding the Job's own placement for that Workflow only; implementation and graders keep the Job's placement. Omit to keep the Job's placement. |
| `credentials` | no | `[]` | Credential-store handles leased for the deploy command (`env:` / `file_env:` targets); see [`deploy.md`](deploy.md#deploy-credentials) |

`mode: manual` deploys only run when explicitly launched. `mode: continuous` additionally auto-triggers a deploy after a landing Workflow succeeds, throttled by `min_interval_minutes` when set (which also throttles repository-level deploy requests). `min_interval_minutes` is a plain integer count of minutes — not a duration string — matching `timeout_minutes` and `hitmap_ttl_days` elsewhere in this file.

## targets

Declares explicit TargetGraph nodes for project-aware dependency selection.
Use `targets:` for reusable dependency nodes (libraries, applications,
prepare commands, build/check nodes) that legacy executable sections can
depend on through `deps:`. A target declared in a nested `.syrus.yml` is
labeled in that file's package, so `desktop/.syrus.yml` target `renderer`
becomes `//desktop:renderer`.

```yaml
targets:
  - name: renderer
    kind: library
    sources: ["src/**/*.ts", "src/**/*.tsx"]

  - name: deps
    kind: prepare
    run: npm ci

  - name: typecheck
    kind: grader
    run: npm run typecheck
    sources: ["src/**/*.ts", "src/**/*.tsx"]
    phases: [review, landing]
    required: true
    timeout_minutes: 10

grade:
  - name: legacy-typecheck
    run: npm run typecheck
    deps: [":renderer", ":deps"]
```

Dependencies are the only graph edges in this initial schema. Relative labels
such as `:renderer` resolve within the declaring `.syrus.yml`; absolute labels
such as `//api:contract` resolve from the repository root. Missing
dependencies, duplicate labels, invalid kinds, and cycles fail TargetGraph
compilation with errors naming the target and owning config where possible.

`kind: builder` is declared through explicit `targets:` rather than a legacy
top-level `build:` section. Builder targets are selected by source/dependency
scope and may run project prepare dependencies before their own command. Use
builder targets for build or bundle work that proves or warms an executable
artifact; use `grade:` for pass/fail validation and `generated:` for committed
codegen output.

## target_graph.imports

Use `target_graph.imports` to explicitly import targets and dependency edges
from an external build-system plugin. Syrus only calls a provider named here;
it does not infer build targets from repository layout. When an import is
active, the imported build-system graph is the base graph and must be precise
for the labels it returns: kinds, source scopes, and dependency edges come from
the provider's Buck/Bazel/Pants-style query, not from Syrus guesses.

```yaml
target_graph:
  imports:
    - provider: bazel
      failures: strict
      config:
        query: //...
```

| Field | Required | Default | Notes |
|---|---|---|---|
| `provider` | yes | — | Key of an Ecosystem provider implementing `target_graph`. |
| `failures` | no | `strict` | `strict` fails graph compilation on provider errors; `warn` records diagnostics and continues. |
| `config` / `options` | no | `{}` | Free-form mapping passed to the provider. |

Syrus declarations layer on top of imported graphs. A `targets:` entry with the
same canonical label as an imported target may only add Syrus execution metadata
(`phases`, `required: true`, `timeout_minutes`). It cannot redefine imported
sources, dependencies, command, or kind; those collisions fail graph
compilation with a message naming both declarations. Use distinct labels for
Syrus-only prepare targets, graders, previews, coverage or workflow helper
nodes, and point them at imported labels through `deps:`.

### targets fields

| Field | Required | Default | Notes |
|---|---|---|---|
| `name` | yes | — | Target name within the declaring package; combined with the package to form `//package:name`. |
| `kind` | no | `library` | One of `default`, `library`, `binary`, `application`, `formatter`, `builder`, `grader`, `prepare`, `generator`, `repo_check`. |
| `sources` | no | — | Glob or array of globs resolved relative to the declaring `.syrus.yml` directory. Absolute paths and `..` segments are rejected. `source_scope` is accepted as an alias. |
| `deps` | no | `[]` | Label string or array of label strings. `dependencies` is accepted as an alias. |
| `run` / `command` | no | — | Shell command metadata for executable targets. |
| `phases` | no | `[]` | Optional phase metadata using the grader phase vocabulary: `review`, `landing`, `ci`, `promotion`. |
| `required` | no | `false` | Optional requiredness metadata for executable validation targets. |
| `timeout_minutes` | no | — | Optional positive integer timeout metadata. |
| `ci_checks` | no | `[]` | String or array of external CI check-run names that prove this target's health when the check completes. Syrus records target health only for mapped checks; an unmapped passing check is not treated as proof for this or any other target. |
| `ci_check_names` | no | `[]` | Alias for `ci_checks`. |
| `github_checks` | no | `[]` | Alias for `ci_checks`, useful when the mapping is specifically to GitHub check-run names. |

When an explicit executable target omits `ci_checks`, Syrus can still map an
external CI check to that target only when the check-run name exactly matches
the target's canonical label (`//package:name`) or target name (`name`; for
legacy grader-style labels, the `grade/` prefix may also be omitted). This
fallback is intentionally exact and narrow so a passing broad CI suite does not
silently mark unrelated targets healthy.

## project

Names the operator-facing project this `.syrus.yml` file belongs to. See
[`target_graph.md`](target_graph.md): a project is a workflow/operator boundary,
while a target is an execution graph node. Declaring `project:` does not change
which commands compile into targets.

Every `.syrus.yml` file has an implicit project even with no `project:` key: the root `.syrus.yml` gets the implicit root project (id `repo`), and a nested `.syrus.yml` (in a subdirectory) gets an implicit project derived from its directory (e.g. `apps/desktop/.syrus.yml` implies id `apps-desktop`, label `apps/desktop`). Most repositories never need to declare `project:` at all.

Declare `project:` when the implicit derivation isn't the right boundary — a directory-derived id collides with another directory, or an operator-facing label reads better than a raw path:

```yaml
# desktop/.syrus.yml
project:
  id: desktop
  label: Desktop App
  kind: desktop_app
```

### project fields

| Field | Required | Default | Notes |
|---|---|---|---|
| `id` | no | derived from the file's directory (`repo` at root) | Must match `[A-Za-z0-9_-]+`. Two files that resolve to the same id — by derivation, explicit declaration, or one of each — fail compilation naming both files. |
| `label` | no | the directory path (nested) or `"Repository"` (root) | Free-form operator-facing display text. |
| `kind` | no | — | Free-form, e.g. `desktop_app`. |
| `path` | no | the directory containing this file | Overrides the project's workflow scope metadata. Preview and review project selection use this path; target labels and legacy target file scopes still come from the `.syrus.yml` file's actual directory. |

The root `.syrus.yml` may declare `project:` too, but only to customize `label`/`kind`. The root project's `id` (`repo`) and `path` (empty) are structural — there is exactly one repository root — so an explicit `project.id`/`project.path` in the root file that disagrees with that is a config error, not a silent override.

## Security review

`security_review:` configures the optional security-focused review loop. It accepts `rounds` (0–10), `required` (default `false`), and a string array of `criteria`. Nested project criteria are scoped to changes in that project. See `security_review.md`.
