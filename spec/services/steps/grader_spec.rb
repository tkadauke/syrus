require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Grader, :ci_only do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:step) do
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 99,
      details: {
        "name" => "tests",
        "command" => "ruby -e 'puts \"durable output\"'",
        "required" => true,
        "timeout_minutes" => 1
      }
    )
  end
  let(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: step.iteration) }
  let(:handler) { described_class.new(run) }

  around do |example|
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    Dir.mktmpdir("syrus-grader") do |dir|
      ENV["SYRUS_DATA_ROOT"] = dir
      example.run
    end
  ensure
    ENV["SYRUS_DATA_ROOT"] = old_data_root
  end

  before do
    # Computed here, not in the `around` block above: `workflow` memoizes
    # `Factories.job`, which validates User#agent_provider against
    # Syrus::PluginRegistry-registered providers. The registry is reset at
    # boot in test env and only repopulated by spec/support/bundled_plugins.rb's
    # global `before` hook, which — like every other `before` hook — only runs
    # once `around` calls `example.run`. Resolving `workflow` before that call
    # (i.e. still inside `around`) raced ahead of that repopulation and made
    # every example in this file fail with "Agent provider is not included in
    # the list" whenever the registry hadn't already been populated by an
    # earlier example in the same process.
    @ws_path = WorkflowWorkspace.path_for(workflow)
    FileUtils.mkdir_p(@ws_path)
    git_opts = { chdir: @ws_path.to_s, exception: true }
    system("git", "init", "--quiet", **git_opts)
    system("git", "config", "user.email", "test@example.com", **git_opts)
    system("git", "config", "user.name", "Test", **git_opts)
    File.write(@ws_path.join("README.md"), "hello\n")
    system("git", "add", "README.md", **git_opts)
    system("git", "commit", "--quiet", "-m", "init", **git_opts)
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
    # Keep ProcessRunner stubs in these unit examples scoped to the grader
    # command. Checkout validation, git snapshots, and inline plugin
    # subscribers run their own ProcessRunner instances and otherwise consume
    # broad stubs intended for the command under test when this file runs in
    # the full CI shard.
    allow(ProcessRunner).to receive(:new).and_call_original
    allow(handler).to receive(:validate_workspace_tracked_files!)
    allow(handler).to receive(:capture_git_status).and_return("")
    allow(handler).to receive(:capture_git_metadata_digest).and_return({})
    allow(Syrus::Events).to receive(:publish)
  end

  it "writes grader output to the workspace file and durable JobLog rows" do
    handler.call

    details = step.reload.details
    expect(@ws_path.join(details["log_path"]).read).to include("durable output")
    expect(run.reload.job_logs.where(kind: "grade_log").order(:sequence).pluck(:chunk).join).to include("durable output")
  end

  # macOS workers have no /proc/self/fd. Without a path-based fallback every
  # grader log there went to /dev/null and failures lost their diagnostics.
  context "on a host without /proc/self/fd" do
    before do
      allow(File).to receive(:directory?).and_call_original
      allow(File).to receive(:directory?).with("/proc/self/fd").and_return(false)
    end

    it "still writes grader output to the workspace log file" do
      handler.call

      details = step.reload.details
      expect(details["diagnostic_warnings"]).to be_blank
      expect(@ws_path.join(details["log_path"]).read).to include("durable output")
    end

    it "does not follow a grader log ancestor symlink" do
      outside = @ws_path.dirname.join("outside-grade-output-no-proc")
      FileUtils.mkdir_p(outside)
      FileUtils.mkdir_p(@ws_path.join(".syrus"))
      FileUtils.ln_s(outside, @ws_path.join(".syrus/grade-output"))

      handler.call

      expect(outside.children).to be_empty
      expect(step.reload.details.dig("diagnostic_warnings", 0, "status")).to eq("unsafe_symlink")
    end
  end

  it "retains only declared regular coverage outputs on the successful Run" do
    FileUtils.mkdir_p(@ws_path.join("coverage"))
    @ws_path.join("coverage/lcov.info").write("TN:\nSF:app/models/user.rb\nDA:1,1\nend_of_record\n")
    outside = @ws_path.dirname.join("outside.info")
    outside.write("secret")
    FileUtils.ln_s(outside, @ws_path.join("coverage/link.info"))
    step.update!(details: step.details.merge(
      "coverage_outputs" => [
        { "artifact" => "coverage/lcov.info", "format" => "lcov" },
        { "artifact" => "../outside.info", "format" => "lcov" },
        { "artifact" => "coverage/link.info", "format" => "lcov" },
        { "artifact" => "coverage/missing.info", "format" => "lcov" },
        { "artifact" => "README.md", "format" => "lcov" },
        { "artifact" => "coverage/lcov.info", "format" => "unknown" }
      ]
    ))

    handler.call

    expect(run.coverage_outputs.count).to eq(1)
    expect(run.coverage_outputs.first.blob.metadata).to include(
      "artifact" => "coverage/lcov.info", "format" => "lcov", "grader_name" => "tests"
    )
    expect(step.reload.details.fetch("coverage_output_results").map { |result| result["status"] })
      .to eq(%w[retained rejected rejected absent rejected rejected])
  end


  it "rejects oversized and coverage-shaped files with invalid content" do
    FileUtils.mkdir_p(@ws_path.join("coverage"))
    @ws_path.join("coverage/not-coverage.info").write("an unrelated build artifact\n")
    oversized = @ws_path.join("coverage/oversized.info")
    File.open(oversized, "wb") { |file| file.truncate(CoverageOutputValidation::MAX_BYTES + 1) }
    step.update!(details: step.details.merge(
      "coverage_outputs" => [
        { "artifact" => "coverage/not-coverage.info", "format" => "lcov" },
        { "artifact" => "coverage/oversized.info", "format" => "lcov" }
      ]
    ))

    handler.call

    expect(run.coverage_outputs).not_to be_attached
    results = step.reload.details.fetch("coverage_output_results")
    expect(results.map { |result| result["status"] }).to eq(%w[rejected rejected])
    expect(results.map { |result| result["reason"] }).to contain_exactly(
      "content is not valid for lcov", "file exceeds #{CoverageOutputValidation::MAX_BYTES} bytes"
    )
  end

  it "preserves workspace metadata recorded during setup" do
    setup_metadata = {
      "prepare_cache" => { "status" => "hit" },
      "target_fingerprints" => { "command_fingerprint" => "checkout-fingerprint" },
      "projected_target_fingerprint" => "checkout-fingerprint",
      "immutable_source_checkout" => { "worker_storage_key" => "worker-a" }
    }
    workspace = instance_double(WorkflowWorkspace, path: @ws_path)
    allow(workspace).to receive(:setup) do
      step.update!(details: step.details.to_h.merge(setup_metadata))
    end
    allow(handler).to receive(:workspace).and_return(workspace)

    handler.call

    expect(step.reload.details).to include(setup_metadata)
    expect(step.details).to include("exit_code" => 0, "output" => include("durable output"))
  end


  # Two production rspec graders finished every example, printed their
  # summaries, then never exited -- 49.2 minutes of total silence before the
  # wall-clock timeout killed them at 60 and failed them exit 124 on a suite
  # that had passed. ProcessRunner's own guidance warns against tight silent
  # timeouts on bursty commands, and a grader opens with bundle install and
  # db:test:prepare, so this is deliberately generous: half the budget, with
  # a ten-minute floor.
  it "gives the graded command a generous silent timeout rather than none" do
    captured = nil
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      captured = kwargs
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call

    expect(captured[:timeout]).to eq(1.minute)
    expect(captured[:silent_timeout]).to eq(10.minutes)
  end

  # Half of a 150-minute budget let a hung rspec worker sit silent for 75
  # minutes on shards that finish in ten. The cap keeps that to twenty, and
  # the stall diagnostic describes the hang inside the silent window.
  [ [ 150, 20.minutes, 10.minutes ], [ 30, 15.minutes, 7.5.minutes ], [ 1, 10.minutes, 5.minutes ] ].each do |minutes, silent, diagnostic|
    it "caps the silent timeout and runs the stall diagnostic inside a #{minutes}-minute budget" do
      step.update!(details: step.details.merge("timeout_minutes" => minutes))
      allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**options|
        throw :grader_options, options
      end

      options = catch(:grader_options) { handler.call }
      expect(options.fetch(:silent_timeout)).to eq(silent)
      expect(options.fetch(:stall_diagnostic).after).to eq(diagnostic)
    end
  end

  it "gives the graded command a stall diagnostic and the environment ecosystems contribute to it" do
    captured = nil
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    plan = Syrus::Host::EcosystemStallDiagnosticsPlan.new(env_append: { "RUBYOPT" => "-r/hooks/dump.rb" }, label: "Ruby")
    allow(Syrus::Plugin::Dispatch).to receive(:call).and_call_original
    allow(Syrus::Plugin::Dispatch).to receive(:call).with(:ecosystem, :stall_diagnostics, anything).and_return([ plan, nil ])
    allow(handler).to receive(:env).and_return({ "RUBYOPT" => "-W0", "PATH" => "/usr/bin" })
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      captured = kwargs
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call

    expect(captured[:env]).to include("RUBYOPT" => "-W0 -r/hooks/dump.rb", "PATH" => "/usr/bin")
    expect(captured[:stall_diagnostic]).to be_a(ProcessRunner::StallDiagnostic)
    expect(captured[:stall_diagnostic].after).to eq(5.minutes.to_f)
  end

  it "runs the grader without ecosystem additions when collecting them fails" do
    captured = nil
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(Syrus::Plugin::Dispatch).to receive(:call).and_call_original
    allow(Syrus::Plugin::Dispatch).to receive(:call).with(:ecosystem, :stall_diagnostics, anything).and_raise(RuntimeError, "boom")
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      captured = kwargs
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call

    expect(captured[:env]).not_to have_key("RUBYOPT")
    expect(captured[:stall_diagnostic]).to be_a(ProcessRunner::StallDiagnostic)
  end

  # A grader killed on time and a grader that failed its assertions are
  # different problems with different owners, and both used to raise
  # "failed (exit <code>)" -- a timeout's code being 124 or blank depending on
  # how it was killed. The CI-repair gate keys off "is the branch red", so the
  # two have to be tellable apart.
  it "says a grader timed out rather than reporting it as a failure" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 124, timed_out: true, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 60.0, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("timeout")
    }
  end

  it "still reports a genuine grader failure as a failure" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 3.0, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 1)
    }
  end

  # A landing round that failed on its quick consistency grader waited for its
  # slowest shard before the repair could start.
  context "as a fail_fast grader of a distributed round" do
    let(:fanout) { workflow.steps.create!(kind: "grader_fanout", position: 90, state: "succeeded") }
    let!(:shard) do
      workflow.steps.create!(kind: "grader", position: 98, state: "queued", depends_on_ids: [ fanout.id ],
                             details: { "name" => "rspec-ci-1-of-8", "command" => "true", "required" => true, "phase" => "landing" })
    end

    before do
      workflow.update_columns(state: "running", started_at: 5.minutes.ago)
      step.update!(depends_on_ids: [ fanout.id ], details: step.details.merge(
        "command" => "ruby -e 'puts \"1 example, 1 failure\"; exit 1'",
        "phase" => "landing",
        GraderFailFast::PHASES_KEY => [ "landing" ]
      ))
    end

    it "stops the rest of its round when it fails, and still fails itself" do
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("grader_failure")
      }

      expect(shard.reload).to have_attributes(state: "cancelled", cancellation_reason: GraderFailFast::CANCELLATION_REASON)
      expect(step.reload.details.dig(GraderFailFast::STOPPED_KEY, "graders")).to eq([ "rspec-ci-1-of-8" ])
    end

    it "leaves its round alone when it passes" do
      step.update!(details: step.details.merge("command" => "true"))

      handler.call

      expect(shard.reload).to be_queued
    end
  end

  # A grader stopped while its workspace was being set up has no process for
  # a kill request to reach.
  it "does not start its command once its Run was stopped during setup" do
    step.update!(details: step.details.merge("command" => "touch command-ran"))
    stopping_workspace = instance_double(WorkflowWorkspace, path: @ws_path)
    allow(stopping_workspace).to receive(:setup) { run.cancel_without_step_cascade! }
    allow(handler).to receive(:workspace).and_return(stopping_workspace)

    expect { handler.call }.to raise_error(Steps::Base::RunEndedExternally)

    expect(@ws_path.join("command-ran")).not_to exist
  end

  it "declares a grader killed for going silent a timeout, not a verdict" do
    fake_result = ProcessRunner::Result.new(
      exit_status: nil, timed_out: false, stopped: false,
      silent_timed_out: true, operator_killed: false,
      aliveness_failed: false, duration_s: 600.0, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("timeout")
      expect(error.problem.evidence).to include(silent_timed_out: true)
    }
  end

  # Production: a jest grader whose test hit its own 15s timeout, and a
  # migration grader whose output said "Command timed out after 120s", were
  # both classified as infrastructure timeouts from their logs. Their process
  # exited 1 -- a verdict on the tree.
  it "declares a grader whose own process exited non-zero a failure even when its output mentions a timeout" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 30.0, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      runner = instance_double(ProcessRunner)
      allow(runner).to receive(:run) do
        kwargs[:on_output_chunk]&.call("Error: Test timed out in 15000ms.\n")
        fake_result
      end
      runner
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
    }
  end

  it "declares checkout contention from the EX_TEMPFAIL exit code as a retryable database_lock Problem" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 75, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 1.0, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      runner = instance_double(ProcessRunner)
      allow(runner).to receive(:run) do
        kwargs[:on_output_chunk]&.call("Another bin/rspec-fast run is already active in this checkout; refusing to share SQLite test databases.\n")
        fake_result
      end
      runner
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("database_lock")
    }
  end

  it "does not read the contention message from a grader that exits 1 as a database_lock" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 1.0, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      runner = instance_double(ProcessRunner)
      allow(runner).to receive(:run) do
        kwargs[:on_output_chunk]&.call("Another bin/rspec-fast run is already active in this checkout; refusing to share SQLite test databases.\n")
        fake_result
      end
      runner
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
    }
  end

  it "does not rerun or adjudicate a successful grader command" do
    step.update!(details: step.details.merge("command" => "echo ran >> executions"))
    expect(BaseRevisionRetry).not_to receive(:call)

    handler.call

    expect(@ws_path.join("executions").read.lines).to eq([ "ran\n" ])
  end


  it "streams grader output through the shared buffered log sink" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      # Simulate RSpec-style output: three dots without newlines, then a newline
      kwargs[:on_output_chunk]&.call(".")
      kwargs[:on_output_chunk]&.call(".")
      kwargs[:on_output_chunk]&.call(".")
      kwargs[:on_output_chunk]&.call("\n")
      instance_double(ProcessRunner, run: fake_result)
    end

    # Keep the interval-based sink from flushing between simulated chunks when
    # a heavily loaded CI worker takes more than a second to construct the
    # ProcessRunner double. This example exercises end-of-stream coalescing;
    # interval flushing is covered by the shared sink examples.
    freeze_time { handler.call }

    log_entries = run.reload.job_logs.where(kind: "grade_log").order(:sequence).pluck(:chunk)
    expect(log_entries.length).to eq(1)
    expect(log_entries.first).to eq("...")
  end

  it "passes the resolved resource grant to grader commands" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(GraderResourceGrant).to receive(:for).with(run: run).and_return(
      GraderResourceGrant::Result.new(cpu_cores: 7, memory_max_bytes: 6 * 1024**3, details: {})
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      expect(kwargs.fetch(:env)).to include(
        "SYRUS_PROCESS_PARALLELISM" => "7",
        "SYRUS_MEMORY_LIMIT_BYTES" => (6 * 1024**3).to_s
      )
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call
  end

  # Regression: focused selectors guessed the base from the checkout's refs.
  # An immutable source checkout has no origin/main and a stacked Job has two
  # origin/* branches, so the guess failed and the focused RSpec grader fell
  # back to the full suite under a focused timeout.
  it "passes the workflow's base ref to grader commands" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    workflow.update!(artifacts: workflow.artifacts.to_h.merge(RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/stack-parent"))
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      expect(kwargs.fetch(:env)).to include("SYRUS_BASE_REF" => "origin/syrus/stack-parent")
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call
    expect(ProcessRunner).to have_received(:new).with(hash_including(kind: "grader"))
  end

  it "omits the memory ceiling when the grader declared no working set" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(GraderResourceGrant).to receive(:for).with(run: run).and_return(
      GraderResourceGrant::Result.new(cpu_cores: 4, memory_max_bytes: nil, details: {})
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      expect(kwargs.fetch(:env)).to include("SYRUS_PROCESS_PARALLELISM" => "4")
      expect(kwargs.fetch(:env)).not_to have_key("SYRUS_MEMORY_LIMIT_BYTES")
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call
  end

  # A grader must still run if grant resolution breaks; the old divisor is the
  # fallback, not an error.
  it "falls back to the host parallelism probe when grant resolution fails" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(GraderResourceGrant).to receive(:for).and_raise(ActiveRecord::StatementInvalid, "boom")
    allow(RunProcessParallelism).to receive(:for).with(run: run).and_return(3)
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      expect(kwargs.fetch(:env)).to include("SYRUS_PROCESS_PARALLELISM" => "3")
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call
  end

  it "flushes a trailing partial line after the process exits" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      # Simulate output that ends without a trailing newline
      kwargs[:on_output_chunk]&.call("no newline at end")
      instance_double(ProcessRunner, run: fake_result)
    end

    handler.call

    log_entries = run.reload.job_logs.where(kind: "grade_log").order(:sequence).pluck(:chunk)
    expect(log_entries.map(&:strip).join).to include("no newline at end")
  end

  it "records timed-out grader runs explicitly" do
    fake_result = ProcessRunner::Result.new(
      exit_status: nil, timed_out: true, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 60.0, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("still running")
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("timeout")
      expect(error.problem.evidence).to include(grader_name: "tests")
    }

    details = step.reload.details
    expect(details["timed_out"]).to be true
    expect(details["exit_code"]).to eq(Steps::Grader::TIMEOUT_EXIT_CODE)
    expect(details).to include(
      "configured_timeout_s" => 60,
      "duration_s" => 60.0,
      "process_outcome" => "timed_out",
      "silent_timed_out" => false
    )
    expect(@ws_path.join(details["log_path"]).read).to include("[timed out after 1 minutes]")
    span = run.reload.command_spans.first
    expect(span.outcome).to eq("timed_out")
    expect(span.exit_status).to eq(Steps::Grader::TIMEOUT_EXIT_CODE)
  end

  it "records silent timeouts as an explicit inconclusive process outcome" do
    fake_result = ProcessRunner::Result.new(
      exit_status: nil, timed_out: false, stopped: false,
      silent_timed_out: true, operator_killed: false,
      aliveness_failed: false, duration_s: 600.2, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader"))
      .and_return(instance_double(ProcessRunner, run: fake_result))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("timeout")
      expect(error.problem.evidence).to include(grader_name: "tests")
    }

    expect(step.reload.details).to include(
      "outcome" => GraderOutcome::INCONCLUSIVE,
      "outcome_reason" => "silent_timed_out",
      "duration_s" => 600.2,
      "configured_timeout_s" => 60,
      "process_outcome" => "silent_timed_out",
      "silent_timed_out" => true
    )
  end

  it "stores failure-focused excerpts for large logs instead of blind tail-only output" do
    step.update!(details: step.details.merge("name" => "work-engine-simulations", "command" => "bin/simulator"))
    large_output = [
      ("scenario ok: success after 1 ticks\n" * 400),
      "pathological merge train: stuck after 5 ticks\n",
      "stuck:\n",
      "  max ticks exhausted\n",
      "  JOB-1=running latest=WF-1/running unit=WU-1/running\n",
      ("later scenario ok: success after 1 ticks\n" * 400)
    ].join
    fake_result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      large_output.scan(/.{1,4096}/m).each { |chunk| kwargs[:on_output_chunk]&.call(chunk) }
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(grader_name: "work-engine-simulations")
    }

    output = step.reload.details.fetch("output")
    expect(output).to include("failure-focused excerpts")
    expect(output).to include("Failure context")
    expect(output).to include("pathological merge train: stuck after 5 ticks")
    expect(output).to include("max ticks exhausted")
    expect(output).to include("Log tail")
  end

  # Regression. Only a few matching lines become excerpts, and they used to be
  # the earliest ones. A parallel test run prints a seed warning naming
  # RuntimeError and one "N examples, 0 failures" per worker, all early and
  # all matching the failure pattern, so the whole snippet budget was spent
  # before the real failure -- and because workers keep printing after one of
  # them fails, the 4KB log tail did not reach back to it either. A failing
  # required grader therefore recorded six non-failures and no failure, which
  # is the state an operator has to debug a stalled merge train from.
  it "surfaces the real failure when benign matches crowd the start of the log" do
    step.update!(details: step.details.merge("name" => "rspec", "command" => "bin/rspec"))
    large_output = [
      ("[seeds] skipping Agent Insights fixture: RuntimeError: Job::Kind has no agent_insight kind\n" * 40),
      ("776 examples, 0 failures\n" * 40),
      ("." * 4000 + "\n"),
      "Failures:\n",
      "\n",
      "  1) WidgetReconciler releases a held widget\n",
      "     Failure/Error: expect(widget.reload).to be_released\n",
      "       the real failure line\n",
      "\n",
      # Other workers keep going after this one failed, so the end of the log
      # is their output rather than the failure.
      ("." * 4000 + "\n"),
      ("812 examples, 0 failures\n" * 40),
      ("." * 4000 + "\n")
    ].join
    fake_result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      large_output.scan(/.{1,4096}/m).each { |chunk| kwargs[:on_output_chunk]&.call(chunk) }
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(grader_name: "rspec")
    }

    output = step.reload.details.fetch("output")
    expect(output).to include("failure-focused excerpts")
    expect(output).to include("the real failure line")
    expect(output).to include("Failure/Error: expect(widget.reload).to be_released")
  end

  it "offsets grader command spans after prepare dependency spans on the same Run" do
    CommandSpan.create!(
      job: job,
      workflow: workflow,
      step: step,
      run: run,
      sequence: 1,
      name: "prepare",
      command_excerpt: "bundle install",
      started_at: 1.minute.ago,
      finished_at: 30.seconds.ago,
      duration_ms: 30_000,
      exit_status: 0,
      outcome: "succeeded"
    )

    handler.call

    expect(run.reload.command_spans.ordered.pluck(:sequence)).to eq([ 1, 2 ])
    expect(run.command_spans.ordered.first.name).to eq("prepare")
    expect(run.command_spans.ordered.second.command_excerpt).to eq("ruby -e 'puts \"durable output\"'")
  end

  it "records a formatter-like warning when a style grader times out" do
    step.update!(details: step.details.merge("name" => "usort", "command" => "usort check ."))
    fake_result = ProcessRunner::Result.new(
      exit_status: nil, timed_out: true, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 60.0, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("checking imports")
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("timeout")
      expect(error.problem.evidence).to include(grader_name: "usort")
    }

    warning = WorkflowWarning.find_by!(kind: "formatter_like_grader_failure")
    expect(warning.workflow).to eq(workflow)
    expect(warning.step).to eq(step)
    expect(warning.severity).to eq("high")
    expect(warning.evidence).to include(
      "grader_name" => "usort",
      "command" => "usort check .",
      "exit_code" => Steps::Grader::TIMEOUT_EXIT_CODE,
      "timed_out" => true,
      "suggested_section" => "formatters"
    )
    expect(warning.suggested_prompt).to include("formatters:")
    expect(warning.suggested_prompt).to include("scoped to changed files")
  end

  it "fails grader runs when ProcessRunner reports a non-exit failure" do
    fake_result = ProcessRunner::Result.new(
      exit_status: nil, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: true, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("parent process disappeared")
      instance_double(ProcessRunner, run: fake_result)
    end

    error = nil
    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |raised| error = raised }

    details = step.reload.details
    expect(details["exit_code"]).to be_nil
    expect(@ws_path.join(details["log_path"]).read).to include("[grader:tests] failed")
    expect(error.problem.code).to eq("worker_died")
    expect(error.problem).to be_retryable
  end

  it "preserves the grader failure when its log is deleted before diagnostics are appended" do
    failed_result = ProcessRunner::Result.new(
      exit_status: 7, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("original stderr evidence\n")
      FileUtils.rm_f(@ws_path.join(".syrus/grade-output/iteration-1/tests.log"))
      instance_double(ProcessRunner, run: failed_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 7)
    }

    details = step.reload.details
    expect(details).to include("exit_code" => 7, "outcome" => "test_failed", "outcome_reason" => "nonzero_exit_with_evidence")
    expect(details.fetch("output")).to include("original stderr evidence", "[grader:tests] failed (exit 7)")
    expect(details.fetch("diagnostic_warnings")).to contain_exactly(
      "code" => "grader_diagnostic_artifact_unavailable",
      "artifact_type" => "grader_log",
      "path" => ".syrus/grade-output/iteration-1/tests.log",
      "status" => "missing"
    )
  end

  it "does not follow a replacement symlink while collecting grader diagnostics" do
    outside = @ws_path.dirname.join("outside.log")
    outside.write("do not alter\n")
    failed_result = ProcessRunner::Result.new(
      exit_status: 2, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      log_path = @ws_path.join(".syrus/grade-output/iteration-1/tests.log")
      FileUtils.rm_f(log_path)
      FileUtils.ln_s(outside, log_path)
      instance_double(ProcessRunner, run: failed_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 2)
    }

    expect(outside.read).to eq("do not alter\n")
    expect(step.reload.details.dig("diagnostic_warnings", 0, "status")).to eq("unsafe_symlink")
  end

  it "does not follow a grader log symlink present before command execution" do
    outside = @ws_path.dirname.join("outside.log")
    outside.write("do not alter\n")
    log_path = @ws_path.join(".syrus/grade-output/iteration-1/tests.log")
    FileUtils.mkdir_p(log_path.dirname)
    FileUtils.ln_s(outside, log_path)
    failed_result = ProcessRunner::Result.new(
      exit_status: 2, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("original stderr evidence\n")
      instance_double(ProcessRunner, run: failed_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 2)
    }

    expect(outside.read).to eq("do not alter\n")
    details = step.reload.details
    expect(details.fetch("output")).to include("original stderr evidence", "[grader:tests] failed (exit 2)")
    expect(details.fetch("diagnostic_warnings")).to contain_exactly(
      "code" => "grader_diagnostic_artifact_unavailable",
      "artifact_type" => "grader_log",
      "path" => ".syrus/grade-output/iteration-1/tests.log",
      "status" => "unsafe_symlink"
    )
  end

  it "does not follow a grader log ancestor symlink present before command execution" do
    outside = @ws_path.dirname.join("outside-grade-output")
    FileUtils.mkdir_p(outside)
    FileUtils.mkdir_p(@ws_path.join(".syrus"))
    FileUtils.ln_s(outside, @ws_path.join(".syrus/grade-output"))
    failed_result = ProcessRunner::Result.new(
      exit_status: 2, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("original stderr evidence\n")
      instance_double(ProcessRunner, run: failed_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 2)
    }

    expect(outside.children).to be_empty
    details = step.reload.details
    expect(details.fetch("output")).to include("original stderr evidence", "[grader:tests] failed (exit 2)")
    expect(details.dig("diagnostic_warnings", 0, "status")).to eq("unsafe_symlink")
  end

  it "does not follow a grader log ancestor symlink replaced after command execution" do
    outside = @ws_path.dirname.join("outside-grade-output")
    FileUtils.mkdir_p(outside)
    failed_result = ProcessRunner::Result.new(
      exit_status: 2, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do
      grade_output = @ws_path.join(".syrus/grade-output")
      FileUtils.rm_rf(grade_output)
      FileUtils.ln_s(outside, grade_output)
      instance_double(ProcessRunner, run: failed_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 2)
    }

    expect(outside.children).to be_empty
    expect(step.reload.details.dig("diagnostic_warnings", 0, "status")).to eq("unsafe_symlink")
  end

  it "bounds oversized grader diagnostic capture and records the truncation" do
    failed_result = ProcessRunner::Result.new(
      exit_status: 3, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do
      log_path = @ws_path.join(".syrus/grade-output/iteration-1/tests.log")
      File.open(log_path, "ab") { |file| file.truncate(described_class::DIAGNOSTIC_CAPTURE_MAX_BYTES + 1) }
      instance_double(ProcessRunner, run: failed_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 3)
    }

    warning = step.reload.details.fetch("diagnostic_warnings").sole
    expect(warning).to include(
      "artifact_type" => "grader_log",
      "status" => "oversized",
      "capture_limit_bytes" => described_class::DIAGNOSTIC_CAPTURE_MAX_BYTES
    )
  end

  it "treats zero-byte grader output as valid rather than a missing artifact" do
    failed_result = ProcessRunner::Result.new(
      exit_status: 4, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader"))
      .and_return(instance_double(ProcessRunner, run: failed_result))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(exit_code: 4)
    }

    expect(step.reload.details.fetch("diagnostic_warnings")).to be_empty
    expect(step.details.fetch("output")).to include("[grader:tests] failed (exit 4)")
  end

  it "handles deletion before capture opening without exposing the absolute path" do
    relative = Pathname.new(".syrus/grade-output/iteration-1/tests.log")
    allow(handler).to receive(:open_workspace_grade_log).and_call_original
    allow(handler).to receive(:open_workspace_grade_log).with(relative, anything).and_raise(Errno::ENOENT)

    handler.call
    warning = step.reload.details.fetch("diagnostic_warnings").sole

    expect(warning).to eq(
      "code" => "grader_diagnostic_artifact_unavailable",
      "artifact_type" => "grader_log",
      "path" => relative.to_s,
      "status" => "missing"
    )
  end

  it "records an unreadable grader log without retaining the filesystem error" do
    relative = Pathname.new(".syrus/grade-output/iteration-1/tests.log")
    allow(handler).to receive(:open_workspace_grade_log).and_call_original
    allow(handler).to receive(:open_workspace_grade_log).with(relative, anything).and_raise(Errno::EACCES)

    handler.call
    warning = step.reload.details.fetch("diagnostic_warnings").sole

    expect(warning.fetch("status")).to eq("unreadable")
    expect(warning.to_json).not_to include(@ws_path.to_s)
  end

  it "sanitizes grader names before using them as diagnostic paths" do
    step.update!(details: step.details.merge("name" => "../../outside"))

    handler.call

    expect(step.reload.details.fetch("log_path")).to eq(".syrus/grade-output/iteration-1/..-..-outside.log")
    expect(@ws_path.dirname.join("outside.log")).not_to exist
  end

  it "fails before running a grader when the checkout is missing a tracked file" do
    allow(handler).to receive(:validate_workspace_tracked_files!).and_call_original
    FileUtils.rm_f(@ws_path.join("README.md"))
    expect(ProcessRunner).not_to receive(:new).with(hash_including(kind: "grader"))

    error = nil
    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |raised| error = raised }

    expect(error.evidence).to include("missing_path" => "README.md")
    expect(error.problem.code).to eq("workspace_checkout_invalid")
    expect(error.problem).to be_retryable
  end

  # The production case: the prepared layer was intact and only this step's
  # private copy came out short, so rebuilding that copy is enough.
  it "rebuilds an immutable step workspace once when the checkout is short, then runs the grader" do
    allow(handler).to receive(:validate_workspace_tracked_files!).and_call_original
    readme = @ws_path.join("README.md")
    FileUtils.rm_f(readme)
    immutable = instance_double(ImmutableSourceCheckout, path: @ws_path, setup: nil)
    allow(immutable).to receive(:rematerialize_step_workspace!) do
      readme.write("restored\n")
      true
    end
    allow(handler).to receive(:workspace).and_return(immutable)

    expect { handler.call }.not_to raise_error

    expect(immutable).to have_received(:rematerialize_step_workspace!).once
    expect(readme).to exist
  end

  it "identifies the missing file when rebuilding does not restore it" do
    allow(handler).to receive(:validate_workspace_tracked_files!).and_call_original
    FileUtils.rm_f(@ws_path.join("README.md"))
    immutable = instance_double(
      ImmutableSourceCheckout,
      path: @ws_path, setup: nil, rematerialize_step_workspace!: true
    )
    allow(handler).to receive(:workspace).and_return(immutable)

    error = nil
    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |raised| error = raised }

    expect(error.evidence).to include("missing_path" => "README.md")
    expect(error.evidence["rematerialized"]).to be(true)
  end

  # A shared prepared layer must never be rebuilt or deleted to repair one
  # grader: the other graders on the host are linking against it.
  it "never asks the workspace to invalidate the shared prepared layer" do
    allow(handler).to receive(:validate_workspace_tracked_files!).and_call_original
    FileUtils.rm_f(@ws_path.join("README.md"))
    immutable = instance_double(
      ImmutableSourceCheckout,
      path: @ws_path, setup: nil, rematerialize_step_workspace!: true
    )
    allow(handler).to receive(:workspace).and_return(immutable)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    expect(ImmutableSourceCheckout.instance_methods).not_to include(:invalidate_prepared_layer!)
  end

  it "does not treat tracked submodule gitlinks as missing files" do
    git_opts = { chdir: @ws_path.to_s, exception: true }
    system(
      "git", "update-index", "--add", "--cacheinfo",
      "160000,aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,vendor/plugin",
      **git_opts
    )

    expect { handler.call }.not_to raise_error
    expect(step.reload.details["exit_code"]).to eq(0)
  end

  it "treats an unexplained missing grader exit status as retryable worker loss" do
    fake_result = ProcessRunner::Result.new(
      exit_status: nil, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")).and_return(instance_double(ProcessRunner, run: fake_result))

    error = nil
    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |raised| error = raised }

    expect(error.problem.code).to eq("worker_died")
    expect(error.problem).to be_retryable
  end

  it "does not record a formatter-like warning for an ordinary failing test grader" do
    fake_result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )

    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      kwargs[:on_output_chunk]&.call("1 failure")
      instance_double(ProcessRunner, run: fake_result)
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(grader_name: "tests")
    }

    expect(WorkflowWarning.where(kind: "formatter_like_grader_failure")).to be_empty
  end

  describe "formatter detection" do
    def formatter_like?(command)
      step.update!(details: step.details.merge("command" => command))
      failure = ProcessRunner::Result.new(exit_status: 1, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil)
      allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader"))
        .and_return(instance_double(ProcessRunner, run: failure))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.problem.code).to eq("grader_failure") }
      workflow.workflow_warnings.where(kind: "formatter_like_grader_failure").any? { |warning| warning.evidence["command"] == command }
    end

    [ "usort check .", "FOO=1 bundle exec rubocop", "npx prettier --check .", "cargo fmt --check" ].each do |command|
      it "matches the executable of the parsed command #{command}" do
        expect(formatter_like?(command)).to be(true)
      end
    end

    [ "bundle exec rspec spec/black-box-tests", "cargo test" ].each do |command|
      it "ignores formatter words that only appear in arguments or names in #{command}" do
        expect(formatter_like?(command)).to be(false)
      end
    end
  end

  describe "disk exhaustion" do
    it "is decided from free space, not from output text" do
      allow(handler).to receive(:disk_nearly_full?).and_return(false)
      fake_result = ProcessRunner::Result.new(
        exit_status: 1, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      )
      allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
        kwargs[:on_output_chunk]&.call("expected error: No space left on device (ENOSPC)")
        instance_double(ProcessRunner, run: fake_result)
      end

      error = nil
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |e| error = e }
      expect(error.problem.code).to eq("grader_failure")
    end

    it "fails as disk_full when the mount is nearly full" do
      allow(handler).to receive(:disk_nearly_full?).and_return(true)
      fake_result = ProcessRunner::Result.new(
        exit_status: 1, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      )
      allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
        kwargs[:on_output_chunk]&.call("boom")
        instance_double(ProcessRunner, run: fake_result)
      end

      error = nil
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |e| error = e }
      expect(error.problem.code).to eq("disk_full")
    end
  end

  it "runs base-revision retry before returning and accepts inherited JUnit failures as a warning" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "base123")
    step.update!(details: step.details.merge(
      "name" => "rspec",
      "junit_output" => ".syrus/grade-output/rspec-junit.xml",
      "failures" => "allow_inherited",
      "base_retry" => { "strategy" => "plugin" }
    ))
    failed_cases = [
      {
        "suite_name" => "spec/models/widget_spec.rb",
        "name" => "Widget fails",
        "file_path" => "spec/models/widget_spec.rb",
        "identity" => "spec/models/widget_spec.rb\0Widget fails"
      }
    ]
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")).and_return(instance_double(ProcessRunner, run: ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )))
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).with(run, "rspec").and_return(failed_cases)
    allow(BaseRevisionRetry).to receive(:call).and_return(BaseRevisionRetry::Result.new(
      ran: true,
      inherited: true,
      reason: "base_retry_failed_cases_match",
      command: "bundle exec rspec spec/models/widget_spec.rb",
      base_failed_identities: [ "spec/models/widget_spec.rb\0Widget fails" ],
      introduced_failed_identities: [],
      output: "1 example, 1 failure",
      method: "focused_files"
    ))

    expect { handler.call }.not_to raise_error

    expect(BaseRevisionRetry).to have_received(:call).with(
      workflow: workflow,
      grader_step: step,
      base_sha: "base123",
      failed_cases: failed_cases,
      log: anything
    )
    expect(step.reload.details).to include(
      "conclusion" => "warning",
      "base_retry_result" => include("method" => "focused_files"),
      "accepted_failure" => include(
        "adjudicator" => "base_revision_retry",
        "reason" => "base_retry_failed_cases_match"
      )
    )
  end

  # The Job page reads base_retry_result["status"], which was never written, so
  # its fallback reported every base retry as "completed" -- including the ones
  # that declined before running. And the output the decline was decided on was
  # dropped, leaving an unactionable reason string as the whole record.
  it "records a declined base-revision retry as unavailable and keeps what it printed" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "base123")
    step.update!(details: step.details.merge(
      "name" => "rspec",
      "junit_output" => ".syrus/grade-output/rspec-junit.xml",
      "failures" => "allow_inherited",
      "base_retry" => { "strategy" => "plugin" }
    ))
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")).and_return(instance_double(ProcessRunner, run: ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )))
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).and_return(
      [ { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget fails" } ]
    )
    allow(BaseRevisionRetry).to receive(:call).and_return(BaseRevisionRetry::Result.new(
      ran: false,
      inherited: false,
      reason: "base_retry_focused_command_timed_out",
      command: "bin/rspec-worker spec/models/widget_spec.rb",
      base_failed_identities: [],
      introduced_failed_identities: [],
      output: "some output\n[brr] timed out after 600s\n",
      method: nil
    ))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(grader_name: "rspec")
    }

    expect(step.reload.details["base_retry_result"]).to include(
      "ran" => false,
      "status" => "unavailable",
      "reason" => "base_retry_focused_command_timed_out",
      "output" => "some output\n[brr] timed out after 600s\n"
    )
    expect(step.details["accepted_failure"]).to be_nil
  end

  # Regression: a declined retry stored its whole printed log, and one such
  # Step outgrew MySQL's sort buffer, failing every ordered read of its
  # Workflow's Steps, so the merge train's collector never started.
  it "stores a failure-focused excerpt, not the whole log, for a declined base-revision retry" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "base123")
    step.update!(details: step.details.merge(
      "name" => "rspec",
      "junit_output" => ".syrus/grade-output/rspec-junit.xml",
      "failures" => "allow_inherited",
      "base_retry" => { "strategy" => "plugin" }
    ))
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")).and_return(instance_double(ProcessRunner, run: ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )))
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).and_return(
      [ { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget fails" } ]
    )
    huge = ("passing line\n" * 40_000) + "[brr] output not parseable\n"
    allow(BaseRevisionRetry).to receive(:call).and_return(BaseRevisionRetry::Result.new(
      ran: false, inherited: false, reason: "base_retry_output_not_parseable",
      command: "bin/rspec-worker spec/models/widget_spec.rb",
      base_failed_identities: [], introduced_failed_identities: [],
      output: huge, method: nil
    ))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /grader rspec failed/)

    output = step.reload.details.dig("base_retry_result", "output")
    expect(huge.bytesize).to be > 400_000
    expect(output.bytesize).to be <= 64 * 1024
    expect(output).to include("[brr] output not parseable")
  end

  # Regression: a shard that broke wholesale listed 1,708 introduced cases;
  # the row outgrew MySQL's sort buffer and every sorted read of its
  # Workflow's Steps that included it failed.
  it "keeps a bounded identity list with the full count when the base retry finds many introduced failures" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "base123")
    step.update!(details: step.details.merge(
      "name" => "rspec",
      "junit_output" => ".syrus/grade-output/rspec-junit.xml",
      "failures" => "allow_inherited",
      "base_retry" => { "strategy" => "plugin" }
    ))
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")).and_return(instance_double(ProcessRunner, run: ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )))
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).and_return(
      [ { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget fails" } ]
    )
    introduced = Array.new(1_708) { |i| "spec/models/widget_#{i}_spec.rb\u0000Widget #{i} fails with a long descriptive example name" }
    allow(BaseRevisionRetry).to receive(:call).and_return(BaseRevisionRetry::Result.new(
      ran: true, inherited: false, reason: "introduced_failures",
      command: "bin/rspec-worker", base_failed_identities: [ "spec/a_spec.rb\u0000a" ],
      introduced_failed_identities: introduced, output: nil, method: "focused_files"
    ))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /grader rspec failed/)

    recorded = step.reload.details["base_retry_result"]
    expect(recorded["introduced_failed_identities"].size).to eq(Steps::Grader::STORED_RETRY_IDENTITIES)
    expect(recorded["introduced_failed_count"]).to eq(1_708)
    expect(recorded["base_failed_count"]).to eq(1)
    expect(step.details.to_json.bytesize).to be < 64 * 1024
  end

  it "still fails when base-revision retry finds candidate-introduced JUnit failures" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "base123")
    step.update!(details: step.details.merge(
      "name" => "rspec",
      "junit_output" => ".syrus/grade-output/rspec-junit.xml",
      "failures" => "allow_inherited",
      "base_retry" => { "strategy" => "plugin" }
    ))
    failed_cases = [ { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget fails" } ]
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")).and_return(instance_double(ProcessRunner, run: ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )))
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).and_return(failed_cases)
    allow(BaseRevisionRetry).to receive(:call).and_return(BaseRevisionRetry::Result.new(
      ran: true,
      inherited: false,
      reason: "base_retry_found_introduced_cases",
      command: "bundle exec rspec spec/models/widget_spec.rb",
      base_failed_identities: [],
      introduced_failed_identities: [ "spec/models/widget_spec.rb\0Widget fails" ],
      output: "1 example, 0 failures",
      method: "focused_files"
    ))
    expect(Adjudicators::KnownFlakyFailure).not_to receive(:adjudicate)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(grader_name: "rspec")
    }
    expect(step.reload.details["accepted_failure"]).to be_nil
  end

  it "runs the configured command without formatter-specific mutation" do
    step.update!(details: step.details.merge("command" => "bin/rspec spec/models --format json --out custom.json"))
    captured_command = nil
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |**kwargs|
      captured_command = kwargs[:command]
      instance_double(ProcessRunner, run: ProcessRunner::Result.new(
        exit_status: 0, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      ))
    end

    handler.call

    expect(captured_command).to eq([ "bash", "-c", "bin/rspec spec/models --format json --out custom.json" ])
  end

  it "scrubs inherited Bundler env and uses workspace-local dependency paths" do
    step.update!(details: step.details.merge(
      "command" => <<~'RUBY'.squish
        ruby -e 'abort "leaked BUNDLE_WITHOUT" if ENV["BUNDLE_WITHOUT"];
        abort "missing BUNDLE_PATH" unless ENV["BUNDLE_PATH"].to_s.include?(".syrus/deps/bundle");
        abort "missing npm cache" unless ENV["NPM_CONFIG_CACHE"].to_s.include?(".syrus/deps/npm-cache")'
      RUBY
    ))

    old_bundle_without = ENV["BUNDLE_WITHOUT"]
    ENV["BUNDLE_WITHOUT"] = "development:test"

    expect { handler.call }.not_to raise_error
    expect(step.reload.details["exit_code"]).to eq(0)
  ensure
    ENV["BUNDLE_WITHOUT"] = old_bundle_without
  end

  it "runs prepare target dependency commands before the grader command" do
    step.update!(details: step.details.merge(
      "command" => "bin/rspec",
      "prepare_targets" => [ { "target_label" => "//:deps", "commands" => [ "npm ci" ] } ]
    ))
    commands = []
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: a_string_matching(/\A(grader|prepare)\z/))) do |**kwargs|
      commands << kwargs[:command]
      instance_double(ProcessRunner, run: ProcessRunner::Result.new(
        exit_status: 0, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      ))
    end

    handler.call

    expect(commands).to eq([
      [ "bash", "-c", "npm ci" ],
      [ "bash", "-c", "bin/rspec" ]
    ])
    results = step.reload.details["prepare_target_results"]
    expect(results).to eq([
      { "target_label" => "//:deps", "status" => "ran", "commands" => [ "npm ci" ], "workdir" => @ws_path.to_s, "reason" => "first use in this workflow workspace (requested by grader:tests)" }
    ])
  end

  it "materializes grader inputs after prepare targets and before the grader command" do
    step.update!(details: step.details.merge(
      "command" => "bin/rspec",
      "runtime_profile_destination" => ".syrus/parallel_runtime_tests.log",
      "prepare_targets" => [ { "target_label" => "//:deps", "commands" => [ "npm ci" ] } ]
    ))
    events = []
    provider = Class.new do
      class << self
        attr_accessor :events

        def materialize_grader_inputs(context)
          events << "materialize:#{context.destination_path}"
        end
      end
    end
    provider.events = events

    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:grader_input_materializer).and_return([ provider ])
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: a_string_matching(/\A(grader|prepare)\z/))) do |**kwargs|
      events << kwargs[:command].last
      instance_double(ProcessRunner, run: ProcessRunner::Result.new(
        exit_status: 0, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      ))
    end

    handler.call

    expect(events).to eq([
      "npm ci",
      "materialize:.syrus/parallel_runtime_tests.log",
      "bin/rspec"
    ])
  end

  it "runs nested prepare targets from their project directory" do
    FileUtils.mkdir_p(@ws_path.join("cli"))
    step.update!(details: step.details.merge(
      "command" => "true",
      "prepare_targets" => [ { "target_label" => "//cli:prepare", "commands" => [ "pwd > prepared-from.txt" ], "project_path" => "cli" } ]
    ))

    handler.call

    # `pwd` in the subprocess reports the resolved path, and on macOS the
    # per-user temp dir lives under a /var -> /private/var symlink, so comparing
    # the literal strings fails there and passes on Linux only by accident.
    expect(File.realpath(@ws_path.join("cli/prepared-from.txt").read.strip))
      .to eq(File.realpath(@ws_path.join("cli").to_s))
    expect(step.reload.details["prepare_target_results"].first["workdir"]).to eq(@ws_path.join("cli").to_s)
  end

  describe "prepare target reuse across grader Steps" do
    let(:other_step) do
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 100,
        details: {
          "name" => "lint",
          "command" => "bin/rubocop",
          "required" => true,
          "timeout_minutes" => 1,
          "prepare_targets" => [ { "target_label" => "//:deps", "commands" => [ "npm ci" ] } ]
        }
      )
    end
    let(:other_run) { other_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: other_step.iteration) }
    let(:other_handler) { described_class.new(other_run) }

    before do
      step.update!(details: step.details.merge(
        "command" => "bin/rspec",
        "prepare_targets" => [ { "target_label" => "//:deps", "commands" => [ "npm ci" ] } ]
      ))
      fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
      allow(other_handler).to receive(:workspace).and_return(fake_ws)
    end

    it "only runs the shared prepare target's commands once for the workflow workspace" do
      npm_ci_runs = 0
      allow(ProcessRunner).to receive(:new).with(hash_including(kind: a_string_matching(/\A(grader|prepare)\z/))) do |**kwargs|
        npm_ci_runs += 1 if kwargs[:command] == [ "bash", "-c", "npm ci" ]
        instance_double(ProcessRunner, run: ProcessRunner::Result.new(
          exit_status: 0, timed_out: false, stopped: false,
          silent_timed_out: false, operator_killed: false,
          aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
        ))
      end

      handler.call
      other_handler.call

      expect(npm_ci_runs).to eq(1)
      expect(step.reload.details["prepare_target_results"].first["status"]).to eq("ran")
      reused = other_step.reload.details["prepare_target_results"].first
      expect(reused["status"]).to eq("reused")
      expect(reused["reason"]).to include("requested by grader:tests")
    end

    it "does not conflate two distinct target labels that a character-substituting sanitizer would collide" do
      # "//a/b:c" and "//a:b_c" both contain characters (`/`, `:`) that a naive
      # gsub-based sanitizer maps onto the same replacement, which would wrongly
      # make the second grader believe its own prepare target already ran.
      step.update!(details: step.details.merge("prepare_targets" => [ { "target_label" => "//a/b:c", "commands" => [ "npm ci" ] } ]))
      other_step.update!(details: other_step.details.merge("prepare_targets" => [ { "target_label" => "//a:b_c", "commands" => [ "npm ci" ] } ]))

      allow(ProcessRunner).to receive(:new).with(hash_including(kind: a_string_matching(/\A(grader|prepare)\z/))) do |**kwargs|
        instance_double(ProcessRunner, run: ProcessRunner::Result.new(
          exit_status: 0, timed_out: false, stopped: false,
          silent_timed_out: false, operator_killed: false,
          aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
        ))
      end

      handler.call
      other_handler.call

      expect(step.reload.details["prepare_target_results"].first["status"]).to eq("ran")
      expect(other_step.reload.details["prepare_target_results"].first["status"]).to eq("ran")
    end
  end

  it "records spans for successful composite grader phases without writing markers to grade logs" do
    step.update!(details: step.details.merge("command" => "printf check && printf install && printf spec"))

    handler.call

    spans = run.reload.command_spans.ordered
    expect(spans.map(&:outcome)).to eq(%w[ succeeded succeeded succeeded ])
    expect(spans.map(&:sequence)).to eq([ 1, 2, 3 ])
    expect(spans.map(&:command_excerpt)).to eq([ "printf check", "printf install", "printf spec" ])
    expect(spans.map(&:spawned_process_id)).to all(be_present)
    expect(SpawnedProcess.find(spans.first.spawned_process_id).command).to eq("printf check && printf install && printf spec")
    expect(@ws_path.join(step.reload.details["log_path"]).read).to eq("checkinstallspec")
  end

  it "records the failing composite phase and preserves shell failure semantics" do
    step.update!(details: step.details.merge("command" => "printf ok && ruby -e 'exit 7' && printf skipped"))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("grader_failure")
      expect(error.problem.evidence).to include(grader_name: "tests")
    }

    spans = run.reload.command_spans.ordered
    expect(spans.map(&:outcome)).to eq(%w[ succeeded failed ])
    expect(spans.last.exit_status).to eq(7)
    expect(spans.map(&:command_excerpt)).not_to include("printf skipped")
  end

  it "logs diagnostics from a family-registered grader provider when the grader fails" do
    step.update!(details: step.details.merge("command" => "ruby -e 'exit 1'"))
    provider = Class.new do
      def self.grader_diagnostics(context)
        [ "family diagnostic for #{context.name}\n", "#{context.command}\n" ]
      end
    end
    stub_const("FamilyGraderDiagnosticsSpecProvider", provider)
    reference = Syrus::Plugin::CapabilityProvider.new(
      plugin_name: "fixture", family: :ecosystem, capability: :grader_diagnostics,
      provider_name: provider.name, key: nil, priority: 0
    )
    allow(Syrus::PluginRegistry).to receive(:capability_providers).and_call_original
    allow(Syrus::PluginRegistry).to receive(:capability_providers)
      .with(:ecosystem, :grader_diagnostics).and_return([ reference ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    logged = run.reload.job_logs.where(kind: "grade_log").order(:sequence).pluck(:chunk).join
    expect(logged).to include("family diagnostic for tests")
    expect(logged).to include("ruby -e 'exit 1'")
  end

  it "does not call augmentors when the grader passes" do
    augmentor = double("augmentor")
    expect(augmentor).not_to receive(:augment_grader_failure)

    allow(Syrus::PluginRegistry).to receive(:capability_providers).and_return([])

    handler.call
  end

  it "records preflight grader spans through the shared grader implementation" do
    preflight_step = Step.create!(
      workflow: workflow,
      kind: "preflight_grader",
      position: 100,
      details: step.details.merge("command" => "printf preflight && printf done")
    )
    preflight_run = preflight_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: preflight_step.iteration)
    preflight_handler = Steps::PreflightGrader.new(preflight_run)
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(preflight_handler).to receive(:workspace).and_return(fake_ws)

    preflight_handler.call

    expect(preflight_run.reload.command_spans.ordered.map(&:command_excerpt)).to eq([ "printf preflight", "printf done" ])
    expect(@ws_path.join(preflight_step.reload.details["log_path"]).to_s).to include("/preflight/tests.log")
  end

  describe "grader side-effect detection" do
    before { allow(handler).to receive(:capture_git_status).and_call_original }
    it "records a grader_side_effect warning when the command leaves uncommitted changes, without affecting grader pass/fail" do
      step.update!(details: step.details.merge("command" => "touch dirty.txt"))

      expect { handler.call }.not_to raise_error

      warning = WorkflowWarning.last
      expect(warning.kind).to eq("grader_side_effect")
      expect(warning.workflow).to eq(workflow)
      expect(warning.step).to eq(step)
      expect(warning.severity).to eq("medium")
      expect(warning.evidence["grader_name"]).to eq("tests")
      expect(warning.evidence["command"]).to eq("touch dirty.txt")
      expect(warning.evidence["changed_files"]).to include("dirty.txt")
      expect(warning.suggested_prompt).to include("tests")
      expect(warning.suggested_prompt).to include("dirty.txt")
      expect(warning.suggested_prompt).to include("formatters:")
    end

    it "records the warning even when the grader command itself fails" do
      step.update!(details: step.details.merge("command" => "touch dirty.txt && ruby -e 'exit 1'"))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)

      expect(WorkflowWarning.where(kind: "grader_side_effect").count).to eq(1)
    end

    it "does not record a warning when the grader leaves the workspace clean" do
      expect { handler.call }.not_to change(WorkflowWarning, :count)
    end
  end

  describe "git metadata immutability" do
    before { allow(handler).to receive(:capture_git_metadata_digest).and_call_original }
    # The prepared tree a checkout is materialized from is shared across the
    # graders on a host, so sharing `.git` is only safe while nothing writes
    # it. Detection, not refusal: failing a landing grader over a repository
    # configuration problem would stall the queue.
    it "records a warning when the command writes repository metadata" do
      step.update!(details: step.details.merge("command" => "git update-ref refs/heads/grader-wrote-this HEAD"))

      expect { handler.call }.not_to raise_error

      warning = WorkflowWarning.where(kind: "grader_mutated_git_metadata").last
      expect(warning).to be_present
      expect(warning.step).to eq(step)
      expect(warning.severity).to eq("medium")
      expect(warning.evidence["grader_name"]).to eq("tests")
      expect(warning.evidence["mutated_paths"]).to include("refs")
      expect(warning.suggested_prompt).to include("scratch repository")
    end

    it "does not record a warning for a grader that only reads the repository" do
      step.update!(details: step.details.merge("command" => "git rev-parse HEAD"))

      expect { handler.call }.not_to raise_error

      expect(WorkflowWarning.where(kind: "grader_mutated_git_metadata")).to be_empty
    end

    # git rewrites .git/index opportunistically on a read when it notices stat
    # changes, which would make every grader that shells out to `git status` a
    # writer of the tree its siblings are reading.
    it "runs the grader command with optional git locks disabled" do
      captured = nil
      allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **kwargs|
        captured = kwargs[:env]
        original.call(**kwargs)
      end

      handler.call

      expect(captured).to include("GIT_OPTIONAL_LOCKS" => "0")
    end
  end

  describe "prepare target side-effect detection" do
    before { allow(handler).to receive(:capture_git_status).and_call_original }
    before do
      step.update!(details: step.details.merge(
        "prepare_targets" => [ { "target_label" => "//:deps", "commands" => [ "touch dirty.txt" ] } ]
      ))
    end

    it "records a prepare_target_side_effect warning when a prepare target leaves uncommitted changes, without affecting grader pass/fail" do
      expect { handler.call }.not_to raise_error

      warning = WorkflowWarning.last
      expect(warning.kind).to eq("prepare_target_side_effect")
      expect(warning.workflow).to eq(workflow)
      expect(warning.step).to eq(step)
      expect(warning.severity).to eq("medium")
      expect(warning.evidence["target_label"]).to eq("//:deps")
      expect(warning.evidence["commands"]).to eq([ "touch dirty.txt" ])
      expect(warning.evidence["changed_files"]).to include("dirty.txt")
      expect(warning.suggested_prompt).to include("//:deps")
      expect(warning.suggested_prompt).to include("dirty.txt")
      expect(warning.suggested_prompt).to include("generated:")
    end

    it "does not re-check for mutation when a later grader Step reuses the same prepare target" do
      handler.call
      expect(WorkflowWarning.where(kind: "prepare_target_side_effect").count).to eq(1)

      other_step = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 100,
        details: {
          "name" => "lint",
          "command" => "true",
          "required" => true,
          "timeout_minutes" => 1,
          "prepare_targets" => [ { "target_label" => "//:deps", "commands" => [ "touch dirty.txt" ] } ]
        }
      )
      other_run = other_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: other_step.iteration)
      other_handler = described_class.new(other_run)
      fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
      allow(other_handler).to receive(:workspace).and_return(fake_ws)

      other_handler.call

      expect(WorkflowWarning.where(kind: "prepare_target_side_effect").count).to eq(1)
      expect(other_step.reload.details["prepare_target_results"].first["status"]).to eq("reused")
    end
  end
end
