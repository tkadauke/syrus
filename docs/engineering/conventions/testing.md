# Testing and workspace safety

Use these rules when writing tests, reviewing diffs, and managing test
workspaces. The first half is the test quality catalog: what makes a test
worth keeping. The second half covers this repository's seams and workspace
safety rules.

## The principle

A good test fails when the behavior it protects breaks, and only then. Every
rule below follows from two properties that pull against each other:

- **Sensitive to breakage.** Revert the fix, or break the behavior on purpose,
  and the test fails with a message that names what broke.
- **Resilient to legitimate change.** A correct refactor, a new caller, an
  added entry, a reworded message, or another change landing beside it leaves
  the test green.

A test that is only sensitive is a change detector: it fails on every edit and
trains people to update it without reading. A test that is only resilient
protects nothing. To get both, pin the test to the **contract** (what a
caller, user or operator can observe) and leave the **implementation** (how it
is done today) free.

Two questions decide most cases:

1. If someone rewrites this code correctly a different way, does the test
   still pass? If not, it tests implementation.
2. If this code stops doing its job, does the test fail? If not, it tests
   nothing.

Check both before you commit. Break the behavior (revert the fix, flip the
condition) and watch the test fail for the right reason. Then imagine a
second, unrelated change touching the same collaborator, list or message, and
ask whether your test would block it.

This matters most in merge trains. Each member passes its own grade before it
joins a train, so a test that fails only in combination is checking something
the combination legitimately changed: a count, a call, an argument list, a
string. Each such failure costs the train a repair and a full regrade.

## Rule catalog

The bad examples are real tests from this repository that had to be edited
after an unrelated change, shortened to the line that broke.

| Rule | In one line |
| --- | --- |
| T1 | Assert outcomes, not interactions |
| T2 | Mock only boundaries you do not own, and let unrelated calls through |
| T3 | Never pin an incidental count |
| T4 | Check a property of every member, not the list or its size |
| T5 | Match structured values, not message text |
| T6 | Test through the public interface |
| T7 | Build state through factories and real code paths |
| T8 | A test owns its world; shared stubs are permissive by default |
| T9 | Synchronize on events, never on wall-clock time |
| T10 | Budgets assert scaling, or a ceiling with stated headroom |
| T11 | Prove the test fails without the change, with a message that names the breakage |
| T12 | Frontend tests find what a user sees and wait for state |

### T1. Assert outcomes, not interactions

Assert what the code produced: a return value, a persisted row, a response,
an enqueued job, an emitted event. Checking that it called a collaborator
with exact arguments copies the implementation into the test, so any new
argument breaks it.

Bad: five tests broke when the retry path started passing a new keyword.

```ruby
expect(RetryFailedStepEnqueuer).to have_received(:call).with(
  workflow:, failed_step: nil, disable_session_resume: false, restart_grade_loop: false
)
```

Good: assert the retry that happened, or, when the call itself is the
contract, name only the argument this test is about.

```ruby
expect(job.workflows.last).to have_attributes(state: "queued", trigger_kind: "retry")
# or, when the call itself is the contract:
expect(RetryFailedStepEnqueuer).to have_received(:call)
  .with(hash_including(workflow:, disable_session_resume: false))
```

### T2. Mock only boundaries you do not own, and let unrelated calls through

Stub external boundaries: GitHub, the agent runner, the clock, the network.
Use the repository's seams (`RunJob.agent_runner`, `PrSummarizer.runner`,
WebMock, `stub_repository_content`) rather than doubling our own classes. A
strict double that refuses every unstubbed message turns every new call into
a test failure somewhere else.

Bad: three tests broke when the failure handler began reading the issue state.

```ruby
client = instance_double(GithubClient)
allow(client).to receive(:delete_branch).and_return(true)
# fetch_issue was never stubbed, so a new read fails the test
```

Good: stub GitHub at the HTTP boundary and let the real client run. The test
states only the responses it is about, and a new read of an already stubbed
resource costs nothing.

```ruby
stub_request(:get, %r{/repos/acme/widgets/issues/42\z})
  .to_return(status: 200, body: { number: 42, state: "closed" }.to_json, headers: { "Content-Type" => "application/json" })
stub_request(:post, %r{/repos/acme/widgets/issues/42/comments\z}).to_return(status: 500)
```

### T3. Never pin an incidental count

A number is a contract only when someone outside the code relies on it. The
count of files in a directory, locks taken, or retries made is how the code
works today. Assert the property the count stood in for.

Bad: this number changed three times in one week, and every change that added
a model had to edit it.

```ruby
expect(item_files.size).to eq(253)
```

Good: the property the layout guarantees, for any number of items.

```ruby
expect(item_files).to all(satisfy { |path| JSON.parse(File.read(path)).fetch("id") == File.basename(path, ".json") })
expect(coverage.fetch("items").map { _1.fetch("id") }).to match_array(item_files.map { File.basename(_1, ".json") })
```

The same applies to `expect(lock_attempts).to eq(2)`, which became 3 when a
fence took one more lock. The behavior was that the retry succeeds after
contention; assert that.

### T4. Check a property of every member, not the list or its size

Audits and allowlists are worth having, but they must ask "does every X
satisfy Y?", never "is the list exactly this?". Two changes that each add a
correct entry must both pass.

Bad: an allowlist storing an exact count per file, so removing a match fails
as "stale" and adding one fails as "new".

```ruby
"app/services/run_failure_classifier.rb" => { count: 21, reason: TEXT_OUTCOME },
```

Good: a ceiling that fails only when things get worse, with a reason per
entry.

```ruby
"app/services/run_failure_classifier.rb" => { at_most: 23, reason: TEXT_OUTCOME },
expect(over_allowance).to be_empty # a file may drop below its allowance freely
```

### T5. Match structured values, not message text

Assert an error class, a Problem code, a status, an enum. Message text is
copy: it gets reworded, translated and shortened. Product code may not decide
outcomes from text (`spec/architecture/no_text_matched_outcomes_spec.rb`), and
tests hold the same line.

Bad:

```ruby
expect { handler.call }.to raise_error(Steps::Base::StepFailed, /lease rejected/)
```

Good:

```ruby
expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |e| expect(e.problem&.code).to eq(expected_code) }
```

Text is the contract only when a person reads it: user-facing copy, a CLI
line an operator scripts against. Then assert it through the locale key or a
dedicated copy test, once.

### T6. Test through the public interface

Never call private methods with `send` or read state with
`instance_variable_get`. A private method is free to move or be renamed, and
the test should not notice.

Bad: broke when redaction moved into a shared helper.

```ruby
redactor = ->(text) { handler.send(:redact, text, [ secret ]) }
```

Good: drive the public step and assert on what reaches the log.

```ruby
handler.call
expect(run.job_logs.pluck(:chunk).join).not_to include(secret)
```

If a private method seems to need its own test, it is a missing object:
extract it and test that object's public interface.

### T7. Build state through factories and real code paths

Create records the way the product does, through `spec/support/factories.rb`
and the services that own them. Hand-assembled rows break in every test that
built one when a new validation tightens what valid means.

Bad: broke in several files when pending retry actions began requiring a
failed workflow.

```ruby
chat_session.pending_actions.create!(action: "retry_job", payload: { "job_id" => job.id })
```

Good: one factory method knows what a retryable Job is, so a new rule updates
one place. Add the method to `Factories` when it does not exist yet, rather
than building the rows inline.

```ruby
job = Factories.job_with_run(workflow_attrs: { state: "failed" }, step_attrs: { state: "failed" })
```

### T8. A test owns its world; shared stubs are permissive by default

A test may constrain its own subject, but must not make shared infrastructure
refuse calls it does not care about. Registries, plugin hooks and tool
catalogs gain contributors from other changes.

Bad: a strict expectation on a shared builder broke when another plugin
started building tool contexts during catalog resolution.

```ruby
expect(McpToolContext).to receive(:from_server_context).with(chat_session:).and_return(ctx)
```

Good: let everything through, then pin the one call this test is about.

```ruby
allow(McpToolContext).to receive(:from_server_context).and_call_original
allow(McpToolContext).to receive(:from_server_context).with(chat_session:).and_return(ctx)
```

### T9. Synchronize on events, never on wall-clock time

Wait for the state you need: a barrier, a latch, a database row, a log line.
A short fixed timeout measures the machine, and graders share machines.

Bad: failed under load on a contended grader.

```ruby
run_concurrent_writers(callers, timeout: 5)
```

Good: order the interleaving with the helper's barrier, and keep the timeout
only as a generous hang guard.

```ruby
callers = [
  ->(barrier) { barrier.wait(:both_read); claim! },
  ->(barrier) { barrier.wait(:both_read); claim! }
]
run_concurrent_writers(callers, timeout: 60)
```

### T10. Budgets assert scaling, or a ceiling with stated headroom

Query and time budgets catch real regressions, so keep them, but pin what
matters: that the cost does not grow with the data. An absolute budget with no
headroom fails the first time anyone adds a legitimate query.

Bad: failed at 55 queries against a budget of 54.

```ruby
expect(statements.size).to be <= 54
```

Good: the N+1 guarantee itself, independent of today's constant.

```ruby
one = capture_performance_budget { get path_with(actions: 1) }
many = capture_performance_budget { get path_with(actions: 10) }
expect(many[:sql_count]).to eq(one[:sql_count])
```

Where an absolute ceiling is needed, give it about 20% headroom and a comment
saying what it protects.

### T11. Prove the test fails without the change, with a message that names the breakage

Every bug fix needs a regression spec that fails without the fix. Do the
check for real: revert the fix, run the spec, restore. Make the failure
message say what broke, so the next reader does not need the source to
understand it. A test that has never been seen failing may not test anything.

### T12. Frontend tests find what a user sees and wait for state

Query by role, label and visible text, not CSS classes, DOM nesting or
component internals. Await the element or request you need (`findBy…`,
`waitFor` on a condition), never a fixed delay. Assert what the user sees,
not the props a child received.

## Special cases

Some tests guard the repository itself rather than a feature. They follow the
same principle, but each kind has its own pattern.

### Architecture and inventory specs

These enforce a policy across the codebase: every controller declares its
scope, every plugin has an icon, no new text-matched outcomes. They are
valuable and should stay, in this form:

- Compute the set from the code, then assert a property of each member
  ("every file referencing `Current.user` is classified"), not "the
  classified list equals this list".
- Ratchets use ceilings, never exact counts. Improving below the ceiling is
  never a failure, and tightening the ceiling is a separate, optional commit.
- An entry that no longer matches anything is reported or cleaned up, not
  failed. A stale allowlist line is harmless; a train that waits an hour for
  it is not.
- The failure message names the offending file and the one-line fix.

### Generated and golden files

Catalogs, plugin docs, schema dumps, recovery matrices and corpus replays
compare a committed file against what the code would generate now. When two
changes each regenerate it, the combination is stale even though both were
right.

- If a generator can produce the file deterministically, list it under
  `.syrus.yml` `generated:` so the `generate` step rewrites it in every repair
  and merge-train round. Its freshness spec then fails only when the generator
  itself fails.
- If the file is a review marker that must not be regenerated blindly (formal
  mirror hashes, acknowledged corpus verdicts), keep the check, but make the
  message say exactly which command to run and which human decision it
  records.
- Never assert a golden file in a feature spec. Feature specs assert
  behavior; one freshness spec per generated file is enough.

### Query and performance budgets

The regression that matters is cost that grows with data, not a constant that
moves by one. Prefer the scaling form from T10. Keep an absolute ceiling only
where a page is known to be slow, with about 20% headroom and a comment naming
the page and why the ceiling exists.

### Concurrency and interleaving specs

These prove ordering guarantees, so they must be deterministic:

- Force each interleaving with barriers or explicit steps; never rely on
  thread scheduling to produce it.
- A timeout is only a hang guard: generous (a minute, not seconds), and its
  failure says which participant never arrived.
- Database-specific specs say which adapter they need and skip cleanly
  elsewhere, as the MySQL locking specs do.

### Broadcasts

Examples run with app events silenced (`AppEvents.silenced?`): no Job rollup,
chat status, resource event or per-user sequence number is built or sent.
They are UI hints that nothing reads back, and sending them took about a tenth
of the suite's time. An example that checks what a change broadcasts asks for
them with the `:app_events` tag, on the example or its group
(`spec/support/app_events.rb`).

That includes checking that a change broadcasts *nothing*. Silenced, an
assertion that `AppUserChannel`, `ActionCable.server` or the
`user_broadcasts` helper saw no event passes whatever the code does. A stub on
`AppEvents.broadcast` itself still sees calls made directly, but not those
that start in a Job, Workflow, Step or Run callback.

### Frontend tests

- Find elements by role and accessible name
  (`getByRole("button", { name: "Approve" })`), so a restyle or restructure
  does not break the test.
- Wait for the request or state the assertion needs; a fixed `setTimeout` or a
  fake-timer advance by a magic number is a race on a busy runner.
- Assert layout only through dedicated geometry tests, such as the locked
  tool-card header ones, never as a side assertion in a behavior test.
- Assert translated copy through the locale key or the English string once,
  in one place.

## Keeping the suite fast

Every review, landing and CI round runs the suite, so a few milliseconds per
example become minutes per round. Measure wall time before and after a
change, over several runs: a profile shows where the time goes, not whether a
rewrite is faster, and some rewrites it suggests come out slower.

- **Share setup the examples only read.** Build the users, repositories and
  Job records a group reads with `let_it_be` or `before_all`
  (`spec/support/before_all.rb`); keep anything an example changes in memory
  in a `let`.
- **Use the lightest factory that builds the state under test.**
  `Factories.job` launches the initial Workflow the way the product does,
  in over two hundred SQL statements. Use `Factories.job_record` when the spec
  does not read workflows, and `Factories.job_with_run` when it needs one
  Workflow, Step and Run.
- **Do not rebuild what the process memoizes.** Registries, tool surfaces and
  kind indexes are built once per process. A harness hook that resets one
  after every example makes the next example that reads it build it again.
  Key a memo on what it is derived from instead (a registry generation, an
  input's identity, a content digest), so a change or a stub still rebuilds
  it. A frozen value that is a pure function of its inputs can be shared.
- **Record once, then copy.** Setup that writes hundreds of rows identical for
  every example but for ids and times can be recorded on first use and copied
  afterwards (`spec/support/full_chat_access.rb`), with one spec proving that
  a copy writes what the real path writes.
- **Whole-tree scans** read and parse each file once per process, rule out
  files and lines that cannot match with a literal check before running large
  patterns, and build an alternation of many literal tokens as a prefix trie
  (`Admin::PluginSourceBoundaryAudit.token_pattern`) rather than a flat union.
- **Spawning a process costs milliseconds to seconds.** Stub the process
  boundary unless the spec exists to exercise it.
- **Do not pay for instrumentation that is off.** Replay-heavy specs silence
  debug SQL logging (`Rails.logger.silence`), and disabled performance
  logging must not read the statements it would have logged.

## Review checklist

For the author before committing, and for any reviewer or review agent. A
"no" is a finding; report it with the rule number.

1. Does each test fail when the behavior it protects breaks, and was that
   seen by reverting the change? (T11)
2. Does it assert an outcome (value, row, response, job, event) rather than
   which methods were called? (T1)
3. Is every double a boundary we do not own, and does it tolerate calls the
   test does not care about? (T2, T8)
4. Is every number in an expectation a contract someone relies on, rather
   than today's count? (T3, T10)
5. Does every list or allowlist assertion check a property of each member,
   with ceilings instead of exact counts? (T4)
6. Are errors matched by class or code, and copy matched only where a person
   reads it? (T5)
7. Is everything reached through public interfaces, with no `send` or
   `instance_variable_get`? (T6)
8. Is state built with factories or the product's own paths, not hand-made
   rows? (T7)
9. Is there no sleep, short fixed timeout, or reliance on thread scheduling?
   (T9)
10. Frontend: are elements found by role and name, with waits on state rather
    than time? (T12)
11. Would a correct, unrelated change landing beside this one leave the test
    green?

When a test fails only in combination with another change (a merge-train
grade, a rebase), fix the test's coupling rather than updating its expected
value. Updating the value makes the next combination fail the same way.

## Seams and workspace safety

- Plugin Playwright fixtures can live in `plugins/<name>/e2e/seed.rb`. The
  `e2e:seed` task loads each file in isolation after seeding the demo users.
  Keep fixtures idempotent and avoid changing unrelated users or settings.
- **Three-dot diffs only** — `git diff <base>...HEAD`, never two-dot.
  Lesson learned the hard way (commit `67b2bf9`).
- **Clones live outside the repo** — under `$SYRUS_DATA_ROOT` (default
  `~/.syrus`). The agent's `chdir` MUST NOT be inside the operator's
  checkout. (Lesson from commit `ced3a65`.)
- **Tests** — RSpec, no FactoryBot. Lightweight `Factories` module in
  `spec/support/`. WebMock + VCR for GitHub. The agent runner is stubbed
  via `RunJob.agent_runner` and `PrSummarizer.runner` test seams; never
  shell out to real `claude` from tests.
- **Concurrent database writers** — use `run_concurrent_writers` from
  `spec/support/concurrent_writer_helper.rb`. Each callable runs on its own
  thread and checked-out connection and receives a barrier; call
  `barrier.wait(:named_point)` immediately before the lookup or write whose
  interleaving matters. Pass `cleanup:` for records committed outside the
  example transaction. These specs must be `:ci_only` and set
  `self.use_transactional_tests = false` because they require real commits
  visible across connections. Plugin specs access the helper through
  `Syrus::Plugin::TestKit`.
- **Failure decisions replay against production** — changes to
  `RunFailureClassifier`, `Problem::Kind` retryability, or AutoRetryJob's
  retryability recheck (`AutoRetryJob.retryability_recheck_skips?`) are
  checked by `spec/lib/failure_corpus/failure_corpus_replay_spec.rb`, which
  replays a sanitized corpus of real production failures
  (`spec/fixtures/failure_corpus/cases.jsonl`) and fails on any retryability
  or recheck flip that `spec/fixtures/failure_corpus/allowlist.yml` does not
  acknowledge with a status and reason. `RAILS_ENV=test bin/rails
  failure_corpus:replay` prints the full drift report. Refresh the corpus
  with `bin/export-failure-corpus` (read-only against production; redaction
  and a verdict-fidelity check run on the instance), then re-run the replay
  and prune or re-acknowledge the allowlist.
