require "rails_helper"
require "tmpdir"

RSpec.describe ImmutableSourceCheckout, :ci_only do
  let(:bare_remote_dir) { Pathname.new(Dir.mktmpdir("syrus-immutable-source-bare")) }
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main", distributed_workflow_dag_enabled: true) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "running") }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "running") }
  let(:creator_step) { Step.create!(workflow: workflow, kind: "grader_fanout", position: 0, state: "succeeded") }
  let(:step) do
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 1,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => snapshot.id }
    )
  end
  let(:second_step) do
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 2,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => snapshot.id }
    )
  end
  let(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running") }
  let(:second_run) { second_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running") }
  let(:snapshot) do
    WorkflowSourceSnapshots.record!(
      workflow: workflow,
      creator_step: creator_step,
      source_sha: main_sha,
      source_ref: "refs/heads/main",
      tree_sha: main_tree_sha
    )
  end

  before do
    Feature.find_or_initialize_by(slug: "distributed_workflow_dag").tap do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
      feature.enabled = true
      feature.save!
    end
    seed_remote(bare_remote_dir)
    @data_root = Dir.mktmpdir("syrus-immutable-source-data")
    ENV["SYRUS_DATA_ROOT"] = @data_root
    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-a\n")
    allow(GithubAuthenticatedGit).to receive(:run) do |repository:, user:, git:, operation_type:, log:, &block|
      block.call("file://#{bare_remote_dir}")
    end
  end

  after do
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(bare_remote_dir)
    FileUtils.rm_rf(@data_root) if @data_root
  end

  it "materializes a detached checkout at the workflow source snapshot SHA" do
    checkout = described_class.new(step)

    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(main_sha)
    expect(sh("git -C #{checkout.path} rev-parse --abbrev-ref HEAD").strip).to eq("HEAD")
    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/main").strip).to eq(main_sha)
    expect(checkout.path.to_s).to include("/workflow-scratch/#{workflow.id}/immutable-checkouts/steps/#{step.id}")
  end

  it "fetches an immutable snapshot through the workspace Git transport without contacting GitHub" do
    register_workspace_transport(url: "file://#{bare_remote_dir}")
    expect(GithubAuthenticatedGit).not_to receive(:run)

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(main_sha)
  end

  it "falls back to authenticated GitHub when the mirror lacks the exact snapshot SHA" do
    stale_remote = Pathname.new(Dir.mktmpdir("syrus-immutable-source-stale-mirror"))
    sh("git init -q --bare #{stale_remote}")
    register_workspace_transport(url: "file://#{stale_remote}")
    expect(GithubAuthenticatedGit).to receive(:run).at_least(:once) do |repository:, user:, git:, operation_type:, log:, &block|
      block.call("file://#{bare_remote_dir}")
    end

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} cat-file -e #{main_sha}^{commit}")).to eq("")
    expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(main_sha)
  ensure
    FileUtils.rm_rf(stale_remote) if stale_remote
  end

  it "recovers a transient mirror failure by registering and retrying the transport" do
    register_workspace_transport(url: "file:///does-not-exist", registered_url: "file://#{bare_remote_dir}")
    expect(GithubAuthenticatedGit).not_to receive(:run)

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(main_sha)
  end

  it "falls back when the mirror fetches a stale base branch" do
    mirror = Pathname.new(Dir.mktmpdir("syrus-immutable-source-stale-base"))
    sh("git clone -q --bare #{bare_remote_dir} #{mirror}")
    expected_base_sha = advance_remote_main("new-base.txt")
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY, expected_base_sha)
    snapshot.update!(source_ref: "refs/syrus/source-snapshots/runs/123", source_sha: feature_sha, tree_sha: feature_tree_sha)
    register_workspace_transport(url: "file://#{mirror}")
    expect(GithubAuthenticatedGit).to receive(:run).at_least(:once) do |repository:, user:, git:, operation_type:, log:, &block|
      block.call("file://#{bare_remote_dir}")
    end

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/main").strip).to eq(expected_base_sha)
  ensure
    FileUtils.rm_rf(mirror) if mirror
  end

  describe "a snapshot ref the mirror does not carry" do
    # A real mirror syncs branches and tags only, so snapshot refs always fall
    # back to the hosting platform.
    let(:branch_mirror) { Pathname.new(Dir.mktmpdir("syrus-immutable-source-branch-mirror")).tap { |dir| sh("git clone -q --bare #{bare_remote_dir} #{dir}") } }
    let(:logs) { [] }
    let(:sleeps) { [] }

    before do
      snapshot.update!(source_ref: "refs/syrus/source-snapshots/runs/123", source_sha: feature_sha, tree_sha: feature_tree_sha)
      register_workspace_transport(url: "file://#{branch_mirror}")
      described_class.retry_sleeper = ->(seconds) { sleeps << seconds }
    end

    after do
      described_class.retry_sleeper = nil
      FileUtils.rm_rf(branch_mirror)
    end

    # Each failure is [output, kind]; a bare String is a failure with no
    # structured kind (nothing established that it was transient).
    def hosting_fetches(failures: [])
      remaining = failures.dup
      calls = []
      allow(GithubAuthenticatedGit).to receive(:run) do |repository:, user:, git:, operation_type:, log:, &block|
        calls << operation_type
        if operation_type == "git_immutable_source_fetch" && (failure = remaining.shift)
          output, kind = failure
          raise GitRunner::GitError.new([ "fetch" ], 128, output, kind: kind)
        end

        block.call("file://#{bare_remote_dir}")
      end
      calls
    end

    it "seeds the default branch from the mirror so the hosting fetch only sends the snapshot's delta" do
      hosting_fetches
      checkout = described_class.new(step, log: ->(line, **) { logs << line })

      checkout.setup

      expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
      expect(logs.join("\n")).to include("seeded objects from the workspace Git transport (main)")
      expect(sh("git -C #{checkout.path} for-each-ref --format='%(refname)' #{described_class::MIRROR_SEED_REF_PREFIX}").strip).to eq("")
    end

    # Regression: a grader fan-out's concurrent hosting fetches had HTTP/2
    # streams reset, and each reset failed the grader -- and the workflow.
    it "retries a reset hosting fetch in place instead of failing the grader" do
      calls = hosting_fetches(failures: [
        [ "error: RPC failed; curl 92 HTTP/2 stream 5 was not closed cleanly: CANCEL (err 8)", :transport_transient ],
        [ "error: RPC failed; curl 56 Recv failure: Connection reset by peer", :transport_transient ]
      ])
      checkout = described_class.new(step, log: ->(line, **) { logs << line })

      checkout.setup

      expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
      expect(calls.count("git_immutable_source_fetch")).to eq(3)
      expect(sleeps.size).to eq(2)
      expect(logs.join("\n")).to include("transient hosting fetch failure", "attempt 1/4")
    end

    it "gives up after the bounded number of attempts" do
      hosting_fetches(failures: Array.new(described_class::HOSTING_FETCH_ATTEMPTS, [ "error: RPC failed; curl 92 HTTP/2 stream 1 was not closed cleanly", :transport_transient ]))

      expect { described_class.new(step).setup }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) { |error|
        expect(error.cause.kind).to eq(:transport_transient)
      }
      expect(sleeps.size).to eq(described_class::HOSTING_FETCH_ATTEMPTS - 1)
    end

    # Regression: the retry used to be decided by matching the output, so a
    # failure whose text merely said "RPC failed" was retried. Only the kind
    # established from exit codes and probes decides.
    it "does not retry a failure whose output merely sounds transient" do
      calls = hosting_fetches(failures: [ [ "remote: hook said RPC failed; early EOF", nil ] ])

      expect { described_class.new(step).setup }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
      expect(calls.count("git_immutable_source_fetch")).to eq(1)
      expect(sleeps).to be_empty
    end

    it "never retries a permanent failure" do
      calls = hosting_fetches(failures: [ [ "fatal: couldn't find remote ref refs/syrus/source-snapshots/runs/123", :ref_missing ] ])

      expect { described_class.new(step).setup }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) { |error|
        expect(error.cause.kind).to eq(:ref_missing)
      }
      expect(calls.count("git_immutable_source_fetch")).to eq(1)
      expect(sleeps).to be_empty
    end
  end

  it "refreshes an existing base ref before accepting a restored checkout" do
    register_workspace_transport(url: "file://#{bare_remote_dir}")
    snapshot.update!(source_ref: "refs/syrus/source-snapshots/runs/123", source_sha: feature_sha, tree_sha: feature_tree_sha)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY, main_sha)
    checkout = described_class.new(step)
    checkout.setup
    expected_base_sha = advance_remote_main("new-restored-base.txt")
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY, expected_base_sha)

    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/main").strip).to eq(expected_base_sha)
  end

  it "verifies a fork upstream base against the upstream repository before accepting its mirror" do
    upstream = Factories.repository(user: user, owner: "upstream", name: "widgets", default_branch: "main")
    repository.update!(upstream_repository: upstream)
    stale_upstream_mirror = Pathname.new(Dir.mktmpdir("syrus-immutable-source-stale-upstream"))
    sh("git clone -q --bare #{bare_remote_dir} #{stale_upstream_mirror}")
    expected_base_sha = advance_remote_main("new-upstream-base.txt")
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY, expected_base_sha)
    snapshot.update!(source_ref: "refs/syrus/source-snapshots/runs/123", source_sha: feature_sha, tree_sha: feature_tree_sha)
    register_workspace_transports(
      repository.id => "file://#{bare_remote_dir}",
      upstream.id => "file://#{stale_upstream_mirror}"
    )
    expect(GithubAuthenticatedGit).to receive(:run).at_least(:once) do |repository:, user:, git:, operation_type:, log:, &block|
      expect(repository).to eq(upstream)
      block.call("file://#{bare_remote_dir}")
    end

    checkout = described_class.new(step)
    checkout.setup

    expect(checkout.base_ref).to eq("upstream/main")
    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/upstream/main").strip).to eq(expected_base_sha)
  ensure
    FileUtils.rm_rf(stale_upstream_mirror) if stale_upstream_mirror
  end

  # A grader is routinely the first thing a worker runs for a workflow whose
  # workspace was cloned on a different node. While this scratch lived under
  # the workspace, materializing the checkout created the workspace path as a
  # shell with no .git in it, and everything that asks "does this workflow
  # have a workspace here?" -- WorkflowWorkspace#setup, the work-engine
  # reconciler's workspace_missing check, RepairPlanner#workspace_available?
  # -- got "yes" for a directory holding no checkout at all.
  it "materializes without creating a workflow workspace that nothing cloned" do
    described_class.new(step).setup

    expect(WorkflowWorkspace.path_for(workflow)).not_to exist
    expect(WorkflowWorkspace.scratch_path_for(workflow)).to be_directory
  end

  it "preserves the workflow base ref when the source snapshot is a synthetic ref" do
    snapshot.update!(
      source_ref: "refs/syrus/source-snapshots/runs/123",
      source_sha: feature_sha,
      tree_sha: feature_tree_sha
    )

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/main").strip).to eq(main_sha)
    expect(sh("git -C #{checkout.path} diff --name-only origin/main...HEAD").lines.map(&:strip)).to eq([ "feature.txt" ])
  end

  # A checkout restored from a prepared layer kept the remote-tracking refs it
  # was built with. A stacked Job's grader then found an origin/main from
  # hours earlier next to its real base, and a repository script that
  # preferred origin/main graded main's newer migrations as the branch's own.
  it "keeps only the base and source refs, dropping a stale origin/main a stacked checkout inherited" do
    sh("git --git-dir=#{bare_remote_dir} update-ref refs/heads/syrus/parent refs/heads/feature")
    workflow.update!(artifacts: { RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/parent" })
    snapshot.update!(source_ref: "refs/syrus/source-snapshots/runs/123", source_sha: feature_sha, tree_sha: feature_tree_sha)
    checkout = described_class.new(step)
    checkout.setup
    # As a checkout restored from a layer built before main moved would hold.
    sh("git -C #{checkout.path} update-ref refs/remotes/origin/main #{main_sha}")

    checkout.setup

    refs = sh("git -C #{checkout.path} for-each-ref --format='%(refname)' refs/remotes").lines.map(&:strip)
    expect(refs).to eq([ "refs/remotes/origin/syrus/parent" ])
    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/syrus/parent").strip).to eq(feature_sha)
  end

  it "keeps origin/HEAD and the source branch for a branch snapshot" do
    checkout = described_class.new(step)
    checkout.setup
    sh("git -C #{checkout.path} update-ref refs/remotes/origin/leftover #{main_sha}")

    checkout.setup

    refs = sh("git -C #{checkout.path} for-each-ref --format='%(refname)' refs/remotes").lines.map(&:strip)
    expect(refs).to contain_exactly("refs/remotes/origin/HEAD", "refs/remotes/origin/main")
  end

  # Regression: a prepared layer carried hundreds of leftover branches, and
  # deleting them one `git update-ref` and one log line at a time held a
  # production grader for over a minute before its command started.
  it "prunes every stale remote-tracking ref in one git transaction with one log line" do
    logs = []
    git = GitRunner.new(workflow: workflow)
    checkout = described_class.new(step, git: git, log: ->(message, **) { logs << message })
    checkout.setup
    25.times { |index| sh("git -C #{checkout.path} update-ref refs/remotes/origin/leftover-#{index} #{main_sha}") }
    allow(git).to receive(:run).and_call_original
    logs.clear

    checkout.setup

    refs = sh("git -C #{checkout.path} for-each-ref --format='%(refname)' refs/remotes").lines.map(&:strip)
    expect(refs).to contain_exactly("refs/remotes/origin/HEAD", "refs/remotes/origin/main")
    expect(git).to have_received(:run).with("update-ref", any_args).once
    expect(logs.grep(/stale remote-tracking/)).to eq([
      "[immutable_source_checkout] removed 25 stale remote-tracking ref(s): " \
      "refs/remotes/origin/leftover-0, refs/remotes/origin/leftover-1, refs/remotes/origin/leftover-10, " \
      "refs/remotes/origin/leftover-11, refs/remotes/origin/leftover-12, ..."
    ])
  end

  # Regression: a prepare cache entry built while the checkout was a
  # namespace-only overlay held almost none of the commit's files. Every later
  # grader in the Workflow linked that tree, found no root .syrus.yml, and
  # failed with "depends on unknown target".
  it "rebuilds a prepare cache entry that is missing tracked files instead of reusing it" do
    described_class.new(step).setup
    published_cache_path = Pathname.new(step.reload.details.dig("prepare_cache", "cache_path"))
    tracked = sh("git -C #{published_cache_path} ls-files").lines.map(&:strip).reject { |file| file.start_with?(".") }.first
    FileUtils.rm_f(published_cache_path.join(tracked))
    second_checkout = described_class.new(second_step, run: second_run)

    second_checkout.setup

    expect(second_step.reload.details.dig("prepare_cache", "status")).not_to eq("hit")
    expect(second_checkout.path.join(tracked)).to exist
  end

  it "fetches the base ref once when setup restores from the local prepare cache" do
    # With a workspace transport (production's git mirror) the base ref is
    # refreshed even when the restored checkout already has one.
    register_workspace_transport(url: "file://#{bare_remote_dir}")
    described_class.new(step).setup
    git = GitRunner.new(workflow: workflow)
    base_fetches = 0
    allow(git).to receive(:run).and_wrap_original do |original, *args, **kwargs|
      base_fetches += 1 if args.first == "fetch" && args.any? { |arg| arg.to_s.end_with?(":refs/remotes/origin/main") }
      original.call(*args, **kwargs)
    end
    second_checkout = described_class.new(second_step, run: second_run, git: git)

    second_checkout.setup

    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("hit")
    expect(base_fetches).to eq(1)
    expect(sh("git -C #{second_checkout.path} rev-parse refs/remotes/origin/main").strip).to eq(main_sha)
    expect(sh("git -C #{second_checkout.path} rev-parse HEAD").strip).to eq(main_sha)
  end

  it "resolves a deleted stacked base branch to the parent's landed commit" do
    parent = Factories.job_record(user: user, repository: repository, state: "closed", landed_sha: feature_sha)
    job.update!(parent_job: parent)
    workflow.update!(artifacts: { RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/deleted-parent" })
    snapshot.update!(
      source_ref: "refs/syrus/source-snapshots/runs/123",
      source_sha: feature_sha,
      tree_sha: feature_tree_sha
    )

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/syrus/deleted-parent").strip).to eq(feature_sha)
  end

  it "resolves a deleted stacked base branch to the default branch without a parent merge commit" do
    parent = Factories.job_record(user: user, repository: repository, state: "closed", landed_sha: nil)
    job.update!(parent_job: parent)
    workflow.update!(artifacts: { RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/deleted-parent" })

    checkout = described_class.new(step)
    checkout.setup

    expect(sh("git -C #{checkout.path} rev-parse refs/remotes/origin/syrus/deleted-parent").strip).to eq(main_sha)
  end

  it "raises when neither the parent merge commit nor the default branch resolves a deleted base" do
    parent = Factories.job_record(user: user, repository: repository, state: "closed", landed_sha: "missing-sha")
    job.update!(parent_job: parent)
    repository.update!(default_branch: "missing-default")
    workflow.update!(artifacts: { RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/deleted-parent" })

    expect { described_class.new(step).setup }
      .to raise_error(WorkflowSourceSnapshots::BaseRefUnavailableError) { |error|
        expect(error.problem.code).to eq("source_snapshot_base_ref_unavailable")
      }
  end

  it "runs normal prepare commands in the immutable checkout dependency environment" do
    checkout = described_class.new(step)

    checkout.setup

    prepared_file = checkout.path.join(".syrus/deps/bundle/prepared.txt")
    expect(prepared_file).to exist
    expect(prepared_file.read).to eq("ready\n")
  end

  # Regression: a main grader's `npm ci` hit ECONNRESET once and failed a
  # required grader, turning main red on network noise. The mutable prepare
  # step already retries a failed command once; this checkout now does too.
  it "retries a prepare command that fails once, as network noise does" do
    update_remote_config(<<~YAML)
      prepare:
        - if [ -f "$BUNDLE_PATH/attempted" ]; then printf 'ready\\n' > "$BUNDLE_PATH/prepared.txt"; else mkdir -p "$BUNDLE_PATH" && touch "$BUNDLE_PATH/attempted" && echo "npm error code ECONNRESET" && exit 1; fi
    YAML
    logs = []
    checkout = described_class.new(step, log: ->(message, **) { logs << message })

    checkout.setup

    expect(checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(logs.join("\n")).to include("prepare command failed; retrying once")
  end

  it "still fails a prepare command that fails on its retry too" do
    update_remote_config(<<~YAML)
      prepare:
        - mkdir -p "$BUNDLE_PATH" && echo attempt >> "$BUNDLE_PATH/attempts" && exit 1
    YAML
    checkout = described_class.new(step)

    expect { checkout.setup }
      .to raise_error(Steps::Base::StepFailed)
    expect(checkout.path.join(".syrus/deps/bundle/attempts").read.lines.size).to eq(2)
  end

  # The grader's dependency install declares why it failed at the source,
  # the same way the mutable prepare step does, so the grader Run is
  # never classified from its logs.
  it "declares a prepare failure retryable network noise when the registry probe fails" do
    allow(PrepareNetworkProbe).to receive(:reachable?).and_return(false)
    update_remote_config(<<~YAML)
      prepare:
        - exit 1
    YAML
    checkout = described_class.new(step)

    expect { checkout.setup }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("prepare_network_transient")
    }
  end

  it "does not read a network error in the output as network noise while the registries are reachable" do
    update_remote_config(<<~YAML)
      prepare:
        - echo "npm error code ECONNRESET" && exit 1
    YAML
    checkout = described_class.new(step)

    expect { checkout.setup }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("prepare_install_failed")
    }
  end

  it "declares a native build that cannot find a worker library the worker's missing dependency, naming the package" do
    update_remote_config(<<~'YAML')
      prepare:
        - "echo \"ld: library 'zstd' not found\" && echo \"An error occurred while installing mysql2 (0.5.7), and Bundler cannot continue.\" && exit 5"
    YAML
    checkout = described_class.new(step)

    expect { checkout.setup }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("worker_environment_missing")
      expect(error.problem.evidence).to include(failed_package: "mysql2 (0.5.7)", missing_name: "zstd", exit_status: 5)
    }
  end

  it "fails loudly on invalid explicit prepare config without recording a prepared cache" do
    update_remote_config("prepare: bundle install\n")
    checkout = described_class.new(step)

    expect { checkout.setup }
      .to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("validation_or_user_error")
        expect(error.problem.evidence).to include(configuration_error: true, source: ".syrus.yml")
      }

    cache_details = step.reload.details.fetch("prepare_cache")
    expect(cache_details).to include(
      "status" => "miss",
      "prepare_source" => ".syrus.yml",
      "command_count" => 0
    )
    expect(checkout.path.join(described_class::PREPARED_MARKER)).not_to exist
    expect(Pathname.new(cache_details.fetch("cache_path")).join(described_class::PREPARED_MARKER)).not_to exist
  end

  it "records prepare cache misses and command spans for the first immutable checkout on a worker" do
    Thread.current[:syrus_current_run] = run

    described_class.new(step).setup

    cache_details = step.reload.details.fetch("prepare_cache")
    expect(cache_details).to include(
      "status" => "miss",
      "worker_storage_key" => "storage-a",
      "workflow_id" => workflow.id,
      "source_snapshot_id" => snapshot.id,
      "source_snapshot_sha" => main_sha,
      "prepare_source" => ".syrus.yml",
      "command_count" => 1
    )
    expect(cache_details["prepare_fingerprint"]).to be_present
    expect(cache_details["cache_key"]).to eq(
      [
        "storage-a",
        workflow.id,
        main_sha,
        cache_details.fetch("prepare_fingerprint")
      ].join(":")
    )
    expect(step.reload.details.fetch("immutable_source_checkout")).to include(
      "worker_storage_key" => "storage-a",
      "source_snapshot_id" => snapshot.id,
      "source_snapshot_sha" => main_sha,
      "source_snapshot_ref" => "refs/heads/main",
      "prepare_cache_status" => "miss",
      "checkout_path" => described_class.path_for(step).to_s
    )
    expect(run.reload.head_sha).to eq(main_sha)
    expect(run.reload.command_spans.ordered.map(&:command_excerpt)).to eq([
      "mkdir -p \"$BUNDLE_PATH\"",
      "printf 'ready\\n' > \"$BUNDLE_PATH/prepared.txt\""
    ])
    expect(run.command_spans.map(&:outcome)).to all(eq("succeeded"))
  ensure
    Thread.current[:syrus_current_run] = nil
  end

  it "records repeated prepare commands as distinct semantic events" do
    repeated_command = "printf 'ready\\n' >> repeated.txt"
    update_remote_config(<<~YAML)
      prepare:
        - #{repeated_command}
        - #{repeated_command}
    YAML
    Thread.current[:syrus_current_run] = run

    described_class.new(step).setup

    spans = run.reload.command_spans.ordered
    expect(spans.pluck(:sequence, :command_excerpt, :outcome)).to eq([
      [ 1, repeated_command, "succeeded" ],
      [ 2, repeated_command, "succeeded" ]
    ])
    expect(spans.pluck(:idempotency_key).uniq.size).to eq(2)
  ensure
    Thread.current[:syrus_current_run] = nil
  end

  it "reuses prepared state for later immutable-source steps with the same worker, workflow, snapshot, and fingerprint" do
    described_class.new(step).setup
    first_cache_details = step.reload.details.fetch("prepare_cache")

    second_checkout = described_class.new(second_step, run: second_run)
    allow(ProcessRunner).to receive(:new).and_call_original

    second_checkout.setup

    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_step.reload.details.fetch("prepare_cache")).to include(
      "status" => "hit",
      "worker_storage_key" => "storage-a",
      "source_snapshot_sha" => main_sha,
      "prepare_fingerprint" => first_cache_details.fetch("prepare_fingerprint"),
      "cache_key" => first_cache_details.fetch("cache_key")
    )
    expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
  end

  it "runs a relocated uv virtualenv after local prepared-layer reuse without changing the shared layer" do
    configure_uv_project
    first_checkout = described_class.new(step)
    first_checkout.setup
    cache_path = Pathname.new(step.reload.details.dig("prepare_cache", "cache_path"))
    cache_before = checkout_manifest(cache_path)
    FileUtils.rm_rf(first_checkout.path)

    second_checkout = described_class.new(second_step, run: second_run)
    second_checkout.setup

    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("hit")
    expect(second_checkout.path.join(".venv/bin/pytest").read).to include("realpath -- \"$0\"")
    expect(second_checkout.path.join(".venv/bin/pytest").realpath.to_s)
      .to eq(second_checkout.path.join(".venv/bin/pytest").to_s)
    expect(sh("cd #{Shellwords.escape(second_checkout.path.to_s)} && uv run pytest -q")).to include("1 passed")
    expect(checkout_manifest(cache_path)).to eq(cache_before)
    expect(cache_path.join("relocation-path.txt").read).not_to eq("#{second_checkout.path}\n")
    expect(File.stat(second_checkout.path.join(".venv/bin/pytest")).ino)
      .not_to eq(File.stat(cache_path.join(".venv/bin/pytest")).ino)
    expect(WorkspaceReuseOutcome.where(run: second_run, kind: "prepare").last)
      .to have_attributes(outcome: "reused_from_archive")
  end

  it "runs a relocated uv virtualenv after prepared-archive restore without changing the restored lower layer" do
    configure_uv_project
    first_checkout = described_class.new(step)
    first_checkout.setup
    FileUtils.rm_rf(first_checkout.path)
    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    enable_grader_fanout_overlay!

    second_checkout = described_class.new(second_step, run: second_run)
    second_checkout.setup

    workspace = second_step.reload.details.fetch("immutable_source_workspace")
    lower_path = Pathname.new(workspace.fetch("lower_path"))
    lower_before = checkout_manifest(lower_path)
    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("archive_hit")
    expect(second_checkout.path.join(".venv/bin/pytest").read).to include("realpath -- \"$0\"")
    expect(second_checkout.path.join(".venv/bin/pytest").realpath.to_s)
      .to eq(second_checkout.path.join(".venv/bin/pytest").to_s)
    expect(sh("cd #{Shellwords.escape(second_checkout.path.to_s)} && uv run pytest -q")).to include("1 passed")
    expect(checkout_manifest(lower_path)).to eq(lower_before)
    expect(lower_path.join("relocation-path.txt").read).not_to eq("#{second_checkout.path}\n")
    expect(lower_path.join(".venv/bin/pytest").open(&:gets)).not_to include(second_checkout.path.to_s)
    expect(second_checkout.path.join(".venv/bin/pytest").open(&:gets)).not_to include(second_checkout.path.to_s)
  end

  # `PrepareCache#store_from!` populates a layer under a dotted temporary name
  # and installs the published name with one rename when the copy finishes, so
  # publication is atomic. Discovery has to respect that: globbing with
  # `File::FNM_DOTMATCH` matched the temporary directory as well, and because
  # the copied checkout already carries the readiness marker, that directory
  # advertises itself as ready while most of its tree is still missing. A
  # grader that restored from it got a partial workspace.
  it "ignores an in-progress layer that is still being copied under its temporary name" do
    described_class.new(step).setup
    published = Pathname.new(step.reload.details.fetch("prepare_cache").fetch("cache_path"))
    cache_parent = published.dirname

    # A layer mid-copy: the marker is already present, the tree is not.
    in_progress = cache_parent.join(".#{published.basename}.version-00000-aaaaaaaaaaaa")
    FileUtils.mkdir_p(in_progress.join(".syrus"))
    FileUtils.cp(
      published.join(described_class::PREPARED_MARKER).to_s,
      in_progress.join(described_class::PREPARED_MARKER).to_s
    )
    # Dir.glob returns sorted paths, so with File::FNM_DOTMATCH this decoy is
    # the first thing discovered -- which is exactly what used to happen to a
    # layer still being copied.
    expect(Dir.glob(cache_parent.join("*", described_class::PREPARED_MARKER).to_s, File::FNM_DOTMATCH).first)
      .to start_with(in_progress.to_s)
    expect(Dir.glob(cache_parent.join("*", described_class::PREPARED_MARKER).to_s).first)
      .to start_with(published.to_s)

    second_checkout = described_class.new(second_step, run: second_run)
    allow(ProcessRunner).to receive(:new).and_call_original
    second_checkout.setup

    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_checkout.path.join("README.md")).to exist
    # The decisive assertion. Selecting the decoy does not surface as a broken
    # workspace: the restore fails InstallArtifactManifest validation, is
    # rescued, and falls back to a full re-prepare -- which produces a correct
    # checkout by the slowest route available and hides the bug. A genuine hit
    # on the published layer runs no prepare command at all.
    expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
    expect(second_step.reload.details.fetch("prepare_cache")).to include("status" => "hit")
  end

  it "mounts an overlay workspace from a prepared cache when the grader fan-out overlay flag is enabled" do
    enable_grader_fanout_overlay!
    described_class.new(step).setup
    first_cache_details = step.reload.details.fetch("prepare_cache")

    second_checkout = described_class.new(second_step, run: second_run)
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount) do |lower_path:, mount_path:, log:|
      copy_tree(lower_path, mount_path)
      log.call("[immutable_source_checkout] overlay workspace mounted in spec")
      ImmutableSourceCheckoutOverlay::Result.new(
        true,
        nil,
        lower_path.to_s,
        mount_path.dirname.join(".#{mount_path.basename}.overlay", "upper").to_s,
        mount_path.dirname.join(".#{mount_path.basename}.overlay", "work").to_s,
        mount_path.to_s
      )
    end
    allow(ProcessRunner).to receive(:new).and_call_original

    second_checkout.setup

    # A published cache entry is a symlink to the concrete
    # `.<name>.version-<pid>-<hex>` directory PrepareCache#store_from! built,
    # so the overlay mounts -- and records -- the version it resolved to rather
    # than the symlink that names it. Pinning the resolved directory is the
    # point of publishing atomically: the symlink can be repointed under a
    # reader, the directory it resolved to cannot.
    # Resolve only the symlink itself, not the whole path: realpath would also
    # rewrite macOS's /var -> /private/var and stop matching what the code saw.
    published = Pathname.new(first_cache_details.fetch("cache_path"))
    resolved_cache_path = published.dirname.join(File.readlink(published))

    expect(ImmutableSourceCheckoutOverlay).to have_received(:mount).with(
      lower_path: resolved_cache_path,
      mount_path: second_checkout.path,
      log: anything
    )
    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_step.reload.details.fetch("immutable_source_workspace")).to include(
      "strategy" => "overlay",
      "lower_path" => resolved_cache_path.to_s,
      "mount_path" => second_checkout.path.to_s
    )
    expect(second_step.reload.details.fetch("prepare_cache")).to include("status" => "hit")
    expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
    expect(WorkspaceReuseOutcome.where(run: second_run, kind: "grader_fanout").last).to have_attributes(
      outcome: "overlay",
      materialization_method: "overlay"
    )
  end

  describe "user-namespace overlay" do
    before do
      enable_grader_fanout_overlay!
      allow(ImmutableSourceCheckoutOverlay).to receive(:capability)
        .and_return(ImmutableSourceCheckoutOverlay::Capability.new(:user_namespace, "direct mount denied", {}))
    end

    # Regression: a namespace-only overlay leaves the host path empty, and the
    # checkout verifies HEAD and compiles the target graph from the host. Every
    # grader on such a worker failed with "not a git repository" or "depends on
    # unknown target", so the checkout must materialize a tree the host can read.
    it "materializes a host-visible hardlink tree instead of a namespace-only overlay" do
      described_class.new(step, run: run).setup
      checkout = described_class.new(second_step, run: second_run)
      checkout.setup

      expect(checkout.path.join("README.md").read).to eq("hello\n")
      expect(checkout).not_to be_namespace_overlay
      expect(second_step.reload.details.fetch("immutable_source_workspace")).to include(
        "strategy" => "hardlink",
        "fallback_reason" => ImmutableSourceCheckout::NAMESPACE_OVERLAY_FALLBACK_REASON,
        "overlay_capability" => "user_namespace"
      )
    end

    it "falls back to a hardlink tree with the reason when the capability is unavailable" do
      allow(ImmutableSourceCheckoutOverlay).to receive(:capability).and_return(
        ImmutableSourceCheckoutOverlay::Capability.new(:unavailable, "no overlay here", {})
      )
      described_class.new(step, run: run).setup
      checkout = described_class.new(second_step, run: second_run)
      checkout.setup

      expect(second_step.reload.details.fetch("immutable_source_workspace")).to include(
        "strategy" => "hardlink", "fallback_reason" => "no overlay here"
      )
      expect(checkout).not_to be_namespace_overlay
    end
  end

  it "falls back to a byte-identical hardlinked tree and records the overlay reason when mounting is unavailable" do
    described_class.new(step).setup
    # As in the overlay-mount example above: the published cache entry is a
    # symlink, and the code works with the concrete version directory it
    # resolves to. Resolve the link itself rather than calling realpath, which
    # would also rewrite macOS /var -> /private/var.
    published_cache_path = Pathname.new(step.reload.details.dig("prepare_cache", "cache_path"))
    cache_path = published_cache_path.dirname.join(File.readlink(published_cache_path))

    copy_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 3,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => snapshot.id }
    )
    copy_checkout = described_class.new(copy_step)
    copy_checkout.setup
    expected_manifest = checkout_manifest(copy_checkout.path)

    enable_grader_fanout_overlay!
    allow(ImmutableSourceCheckoutOverlay).to receive(:capability).and_return(
      ImmutableSourceCheckoutOverlay::Capability.new(
        :unavailable, "overlayfs is not listed in /proc/filesystems", { "overlay_in_proc_filesystems" => false }
      )
    )
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount).and_return(
      ImmutableSourceCheckoutOverlay::Result.new(
        false,
        "overlayfs is not listed in /proc/filesystems",
        cache_path.to_s,
        nil,
        nil,
        described_class.path_for(second_step).to_s
      )
    )

    fallback_checkout = described_class.new(second_step, run: second_run)
    fallback_checkout.setup

    expect(fallback_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(checkout_manifest(fallback_checkout.path)).to eq(expected_manifest)
    # Hard links, not a byte copy: the tree is ~69,000 entries and copying it
    # per grader is what made a graded landing attempt slow. The manifest above
    # is what "byte-identical" has to mean here, and links satisfy it.
    expect(second_step.reload.details.fetch("immutable_source_workspace")).to include(
      "strategy" => "hardlink",
      "fallback_reason" => "overlayfs is not listed in /proc/filesystems",
      "overlay_capability" => "unavailable",
      "overlay_diagnostics" => { "overlay_in_proc_filesystems" => false },
      "lower_path" => cache_path.to_s,
      "mount_path" => fallback_checkout.path.to_s
    )
    expect(File.stat(fallback_checkout.path.join("README.md")).ino)
      .to eq(File.stat(cache_path.join("README.md")).ino)
    expect(WorkspaceReuseOutcome.where(step: second_step, kind: "grader_fanout").last).to have_attributes(
      outcome: "hardlink",
      fallback_reason: "overlayfs is not listed in /proc/filesystems"
    )
  end

  it "records a copy fallback when overlay and hardlinks are unavailable" do
    described_class.new(step).setup
    enable_grader_fanout_overlay!
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount).and_return(
      ImmutableSourceCheckoutOverlay::Result.new(false, "overlay unavailable", nil, nil, nil, nil)
    )
    allow(ImmutableSourceCheckoutLinkTree).to receive(:link).and_return(
      ImmutableSourceCheckoutLinkTree::Result.new(false, "cross-device link", [])
    )

    described_class.new(second_step, run: second_run).setup

    expect(WorkspaceReuseOutcome.where(step: second_step, kind: "grader_fanout").last).to have_attributes(
      outcome: "copy",
      materialization_method: "copy",
      fallback_reason: "overlay unavailable"
    )
  end

  it "keeps overlay materialization diagnostics scoped to each grader Run across retries" do
    described_class.new(step).setup
    # As in the overlay-mount example above: the published cache entry is a
    # symlink, and the code works with the concrete version directory it
    # resolves to. Resolve the link itself rather than calling realpath, which
    # would also rewrite macOS /var -> /private/var.
    published_cache_path = Pathname.new(step.reload.details.dig("prepare_cache", "cache_path"))
    cache_path = published_cache_path.dirname.join(File.readlink(published_cache_path))
    enable_grader_fanout_overlay!
    retry_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 3,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => snapshot.id }
    )

    first_run = retry_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running")
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount) do |lower_path:, mount_path:, log:|
      copy_tree(lower_path, mount_path)
      log.call("[immutable_source_checkout] overlay workspace mounted in spec")
      ImmutableSourceCheckoutOverlay::Result.new(
        true,
        nil,
        lower_path.to_s,
        mount_path.dirname.join(".#{mount_path.basename}.overlay", "upper").to_s,
        mount_path.dirname.join(".#{mount_path.basename}.overlay", "work").to_s,
        mount_path.to_s
      )
    end

    first_checkout = described_class.new(retry_step, run: first_run)
    first_checkout.setup

    FileUtils.rm_rf(first_checkout.path)
    second_run = retry_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running")
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount).and_return(
      ImmutableSourceCheckoutOverlay::Result.new(
        false,
        "overlayfs is not listed in /proc/filesystems",
        cache_path.to_s,
        nil,
        nil,
        described_class.path_for(retry_step).to_s
      )
    )

    described_class.new(retry_step, run: second_run).setup

    first_log = materialization_log_for(first_run)
    second_log = materialization_log_for(second_run)
    expect(JSON.parse(first_log.delete_prefix("[immutable_source_workspace] "))).to include(
      "strategy" => "overlay",
      "lower_path" => cache_path.to_s
    )
    expect(JSON.parse(second_log.delete_prefix("[immutable_source_workspace] "))).to include(
      "strategy" => "hardlink",
      "fallback_reason" => "overlayfs is not listed in /proc/filesystems",
      "lower_path" => cache_path.to_s
    )
    expect(retry_step.reload.details.fetch("immutable_source_workspace")).to include(
      "strategy" => "hardlink",
      "fallback_reason" => "overlayfs is not listed in /proc/filesystems"
    )
  end

  it "publishes prepare cache replacements without exposing a missing checkout to readers" do
    cache = test_prepare_cache
    source = Dir.mktmpdir("syrus-prepare-cache-source")
    File.write(File.join(source, "sentinel.txt"), "old\n")
    cache.store_from!(source)
    File.write(File.join(source, "sentinel.txt"), "new\n")

    observe_cache_publication(cache) { cache.store_from!(source) }

    expect(cache.path.join("sentinel.txt").read).to eq("new\n")
  ensure
    FileUtils.rm_rf(source) if source
  end

  it "replaces an existing prepare cache entry without nesting the new tree inside the old path" do
    cache = test_prepare_cache
    first_source = Dir.mktmpdir("syrus-prepare-cache-first")
    second_source = Dir.mktmpdir("syrus-prepare-cache-second")
    File.write(File.join(first_source, "sentinel.txt"), "old\n")
    File.write(File.join(second_source, "sentinel.txt"), "new\n")
    File.write(File.join(second_source, "fresh.txt"), "fresh\n")

    cache.store_from!(first_source)
    cache.store_from!(second_source)

    expect(cache.path.join("sentinel.txt").read).to eq("new\n")
    expect(cache.path.join("fresh.txt").read).to eq("fresh\n")
    expect(cache.path.children.map { |child| child.basename.to_s }).to contain_exactly("fresh.txt", "sentinel.txt")
  ensure
    FileUtils.rm_rf(first_source) if first_source
    FileUtils.rm_rf(second_source) if second_source
  end

  it "atomically replaces a legacy directory cache entry without exposing a missing path" do
    # The atomic swap uses renameat2/RENAME_EXCHANGE, which is Linux-only.
    # Workers run Linux; a developer machine cannot exercise this path, and
    # asserting it there only produces a failure nobody can act on.
    skip "renameat2 RENAME_EXCHANGE is Linux-only" unless RbConfig::CONFIG["host_os"].to_s.include?("linux")
    cache = test_prepare_cache
    source = Dir.mktmpdir("syrus-prepare-cache-source")
    FileUtils.mkdir_p(cache.path)
    File.write(cache.path.join("sentinel.txt"), "old\n")
    File.write(File.join(source, "sentinel.txt"), "new\n")

    observe_cache_publication(cache) { cache.store_from!(source) }

    expect(cache.path).to be_symlink
    expect(cache.path.join("sentinel.txt").read).to eq("new\n")
  ensure
    FileUtils.rm_rf(source) if source
  end

  it "retries prepare cache publication when a source entry disappears during the copy walk" do
    cache = test_prepare_cache
    source = Dir.mktmpdir("syrus-prepare-cache-source")
    File.write(File.join(source, "sentinel.txt"), "ready\n")
    calls = 0
    allow(FileUtils).to receive(:cp_r).and_wrap_original do |original, *args, **kwargs|
      calls += 1
      raise Errno::ENOENT, "vanished" if calls == 1

      kwargs.empty? ? original.call(*args) : original.call(*args, **kwargs)
    end

    cache.store_from!(source)

    expect(calls).to be > 1
    expect(cache.path.join("sentinel.txt").read).to eq("ready\n")
  ensure
    FileUtils.rm_rf(source) if source
  end

  it "preserves root symlinks when restoring a local prepare cache" do
    first_checkout = described_class.new(step)
    first_checkout.setup
    FileUtils.rm_rf(first_checkout.path)

    second_checkout = described_class.new(second_step, run: second_run)
    second_checkout.setup

    link = second_checkout.path.join("AGENTS.md")
    expect(link).to be_symlink
    expect(link.readlink.to_s).to eq("CLAUDE.md")
    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("hit")
  end

  it "does not restore a legacy prepare cache that may have dereferenced root symlinks" do
    first_checkout = described_class.new(step)
    first_checkout.setup
    cache_path = Pathname.new(step.reload.details.dig("prepare_cache", "cache_path"))
    marker_path = cache_path.join(described_class::PREPARED_MARKER)
    marker = JSON.parse(marker_path.read).except("prepare_cache_format_version")
    marker_path.write(JSON.pretty_generate(marker))
    FileUtils.rm_f(cache_path.join("AGENTS.md"))
    File.write(cache_path.join("AGENTS.md"), "dereferenced legacy copy\n")
    snapshot.reload.prepared_workspace_archive.purge
    FileUtils.rm_rf(first_checkout.path)

    second_checkout = described_class.new(second_step)
    second_checkout.setup

    expect(second_checkout.path.join("AGENTS.md")).to be_symlink
    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("miss")
  end

  it "invalidates a local prepare cache whose marker claims missing Node package binaries" do
    plan = RepoPrepPlan::Result.ok(
      source: ".syrus.yml",
      commands: [
        <<~BASH.squish
          mkdir -p node_modules/typescript node_modules/.bin .syrus/deps/bundle &&
          printf '{"scripts":{"typecheck":"tsc --noEmit"}}' > package.json &&
          printf '{"packages":{"":{"devDependencies":{"typescript":"1.0.0"}},"node_modules/typescript":{"bin":{"tsc":"bin/tsc","tsserver":"bin/tsserver"}}}}' > package-lock.json &&
          printf '{"name":"typescript","bin":{"tsc":"bin/tsc","tsserver":"bin/tsserver"}}' > node_modules/typescript/package.json &&
          printf '#!/bin/sh\\n' > node_modules/.bin/tsc &&
          printf '#!/bin/sh\\n' > node_modules/.bin/tsserver &&
          chmod +x node_modules/.bin/tsc node_modules/.bin/tsserver &&
          printf 'ready\\n' > .syrus/deps/bundle/prepared.txt
        BASH
      ]
    )
    allow(RepoPrepPlan).to receive(:for).and_return(plan)

    described_class.new(step).setup
    cache_path = Pathname.new(step.reload.details.fetch("prepare_cache").fetch("cache_path"))
    snapshot.reload.prepared_workspace_archive.purge
    FileUtils.rm_rf(cache_path.join("node_modules/typescript"))
    FileUtils.rm_f(cache_path.join("node_modules/.bin/tsc"))
    FileUtils.rm_f(cache_path.join("node_modules/.bin/tsserver"))
    allow(ProcessRunner).to receive(:new).and_call_original

    second_checkout = described_class.new(second_step)
    second_checkout.setup

    expect(second_step.reload.details.fetch("prepare_cache")).to include("status" => "miss")
    expect(second_checkout.path.join("node_modules/.bin/tsc")).to exist
    expect(ProcessRunner).to have_received(:new).with(hash_including(kind: "prepare"))
  end

  # Regression: the manifest expected every locked package's executable in the
  # top-level node_modules/.bin, where npm never links a package that exists
  # only nested under another (Syrus's lock has such a sass). Every restore of
  # the local cache failed validation, so the next grader on the host repeated
  # the full dependency install the previous one had just finished.
  it "reuses the local prepare cache when the lock holds a package only nested under another" do
    commit_to_remote_main(
      "package.json" => '{"name":"app"}',
      "package-lock.json" => JSON.generate("packages" => {
        "" => { "name" => "app" },
        "node_modules/host" => {},
        "node_modules/host/node_modules/sass" => { "bin" => { "sass" => "sass.js" } }
      })
    )
    plan = RepoPrepPlan::Result.ok(
      source: ".syrus.yml",
      commands: [
        <<~BASH.squish
          mkdir -p node_modules/host/node_modules/sass node_modules/host/node_modules/.bin &&
          printf '{"name":"sass","bin":{"sass":"sass.js"}}' > node_modules/host/node_modules/sass/package.json &&
          printf '#!/bin/sh\\n' > node_modules/host/node_modules/.bin/sass &&
          chmod +x node_modules/host/node_modules/.bin/sass
        BASH
      ]
    )
    allow(RepoPrepPlan).to receive(:for).and_return(plan)
    described_class.new(step).setup
    allow(ProcessRunner).to receive(:new).and_call_original

    second_checkout = described_class.new(second_step, run: second_run)
    second_checkout.setup

    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("hit")
    expect(second_checkout.path.join("node_modules/host/node_modules/.bin/sass")).to exist
    expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
  end

  it "restores prepared state from the source snapshot archive on another worker storage root" do
    described_class.new(step).setup
    first_cache_details = step.reload.details.fetch("prepare_cache")
    expect(snapshot.reload.prepared_workspace_archive).to be_attached

    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    second_checkout = described_class.new(second_step)
    allow(ProcessRunner).to receive(:new).and_call_original

    second_checkout.setup

    second_cache_details = second_step.reload.details.fetch("prepare_cache")
    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_cache_details).to include(
      "status" => "archive_hit",
      "worker_storage_key" => "storage-b",
      "workflow_id" => workflow.id,
      "source_snapshot_id" => snapshot.id,
      "source_snapshot_sha" => main_sha,
      "prepare_fingerprint" => first_cache_details.fetch("prepare_fingerprint")
    )
    expect(second_cache_details["cache_key"]).not_to eq(first_cache_details.fetch("cache_key"))
    expect(second_step.reload.details.fetch("immutable_source_checkout")).to include(
      "worker_storage_key" => "storage-b",
      "prepare_cache_status" => "archive_hit"
    )
    expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
  end

  # The point of keying the layer by prepare fingerprint: the dependency
  # closure is identical across revisions (production saw 2 distinct
  # fingerprints in 14 days against 89 archives), so a second revision reuses
  # the cached tree and checks its own source out on top, instead of
  # downloading another 526 MB archive and untarring 1.6 GB of mostly
  # identical bytes.
  it "serves a different revision from the cached layer instead of downloading its archive" do
    enable_grader_fanout_overlay!
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount).and_return(
      ImmutableSourceCheckoutOverlay::Result.new(false, "overlayfs is not listed in /proc/filesystems", nil, nil, nil, nil)
    )
    described_class.new(step).setup
    first_archive = snapshot.reload.prepared_workspace_archive
    expect(first_archive).to be_attached
    # A fresh worker storage root takes the archive path -- the local prepare
    # cache belongs to the storage that built it -- so this is the checkout
    # that downloads the archive and populates the layer. It now sits at
    # main's revision.
    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    described_class.new(second_step).setup

    feature_snapshot = WorkflowSourceSnapshots.record!(
      workflow: workflow,
      creator_step: creator_step,
      source_sha: feature_sha,
      source_ref: "refs/syrus/source-snapshots/runs/123",
      tree_sha: feature_tree_sha
    )
    # The same dependency layer, offered to the next revision: one blob, its
    # metadata describing the revision that is asking for it.
    feature_snapshot.prepared_workspace_archive.attach(first_archive.blob)
    feature_snapshot.prepared_workspace_archive.blob.update!(
      metadata: first_archive.blob.metadata.merge(
        "source_snapshot_id" => feature_snapshot.id,
        "source_sha" => feature_sha,
        "source_ref" => "refs/syrus/source-snapshots/runs/123",
        "tree_sha" => feature_tree_sha
      )
    )
    feature_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 4,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => feature_snapshot.id }
    )
    allow(ProcessRunner).to receive(:new).and_call_original
    logs = []
    feature_checkout = described_class.new(feature_step, log: ->(message, **) { logs << message })

    feature_checkout.setup

    expect(logs.join("\n")).to include("prepared layer cache hit")
    expect(logs.join("\n")).to include("moving the checkout to #{feature_sha.first(9)}")
    expect(sh("git -C #{feature_checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
    expect(feature_checkout.path.join("feature.txt")).to exist
    expect(feature_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
  end

  it "preserves root symlinks when restoring a prepared archive on another worker" do
    described_class.new(step).setup
    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")

    second_checkout = described_class.new(second_step)
    second_checkout.setup

    link = second_checkout.path.join("AGENTS.md")
    expect(link).to be_symlink
    expect(link.readlink.to_s).to eq("CLAUDE.md")
    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("archive_hit")
  end

  it "restores the source checkout from the prepared archive before fetching on a fresh worker" do
    described_class.new(step).setup
    expect(snapshot.reload.prepared_workspace_archive).to be_attached

    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    allow(GithubAuthenticatedGit).to receive(:run).and_raise("unexpected remote fetch")

    second_checkout = described_class.new(second_step, run: second_run)
    second_checkout.setup

    expect(sh("git -C #{second_checkout.path} rev-parse HEAD").strip).to eq(main_sha)
    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_step.reload.details.fetch("prepare_cache")).to include(
      "status" => "archive_hit",
      "worker_storage_key" => "storage-b",
      "source_snapshot_sha" => main_sha
    )
    expect(WorkspaceReuseOutcome.where(step: second_step, kind: "prepare").last).to have_attributes(
      outcome: "reused_from_archive"
    )
  end

  it "clears a failed archive overlay before fetching a complete checkout" do
    update_remote_config(<<~YAML)
      prepare:
        - mkdir -p "$BUNDLE_PATH" && printf 'ready\\n' > "$BUNDLE_PATH/prepared.txt"
      grade:
        - name: backend
          run: bin/test
    YAML
    second_step.update!(details: second_step.details.merge("target_label" => "//:grade/backend"))
    described_class.new(step).setup
    expect(snapshot.reload.prepared_workspace_archive).to be_attached

    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    enable_grader_fanout_overlay!
    allow(ImmutableSourceCheckoutOverlay).to receive(:capability)
      .and_return(ImmutableSourceCheckoutOverlay::Capability.new(:user_namespace, "direct mount denied", {}))
    logs = []
    checkout = described_class.new(second_step, log: ->(message, **) { logs << message })
    allow(checkout).to receive(:move_checkout_to_snapshot!) do
      raise Errno::ENOENT, checkout.path.join(".git/info/exclude").to_s
    end

    checkout.setup

    expect(logs.join("\n")).to include("prepared archive overlay checkout restore failed; falling back to source fetch")
    expect(checkout).not_to be_namespace_overlay
    expect(checkout.path.join("README.md")).to be_file
    expect(checkout.path.join("Gemfile.lock")).to be_file
    expect(checkout.path.join(".syrus.yml")).to be_file
    expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(main_sha)
    expect(second_step.reload.details.fetch("target_fingerprints").fetch("command_fingerprint"))
      .to match(/\A[0-9a-f]{64}\z/)
  end

  it "rejects a prepared archive from a different worker capability environment" do
    allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata).and_return(worker_environment("macos"))
    described_class.new(step).setup
    first_cache_details = step.reload.details.fetch("prepare_cache")
    expect(snapshot.reload.prepared_workspace_archive).to be_attached

    allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata).and_return(worker_environment("linux"))
    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    allow(ProcessRunner).to receive(:new).and_call_original

    second_checkout = described_class.new(second_step)
    second_checkout.setup

    second_cache_details = second_step.reload.details.fetch("prepare_cache")
    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_cache_details).to include(
      "status" => "miss",
      "worker_storage_key" => "storage-b",
      "source_snapshot_sha" => main_sha
    )
    expect(second_cache_details.fetch("prepare_fingerprint")).not_to eq(first_cache_details.fetch("prepare_fingerprint"))
    expect(ProcessRunner).to have_received(:new).with(hash_including(kind: "prepare"))
  end

  it "refreshes target fingerprints on the worker that executes the immutable grader" do
    stale_fingerprints = {
      "input_fingerprint" => "stale-input",
      "command_fingerprint" => "stale-command",
      "environment_fingerprint" => "stale-environment",
      "metadata" => { "worker_environment" => worker_environment("macos") }
    }
    step.update!(details: step.details.merge(
      "target_label" => "//:grade/backend",
      "target_fingerprints" => stale_fingerprints
    ))
    update_remote_config(<<~YAML)
      prepare:
        - mkdir -p "$BUNDLE_PATH" && printf 'ready\\n' > "$BUNDLE_PATH/prepared.txt"
      grade:
        - name: backend
          run: bin/test
          capabilities:
            os: linux
    YAML
    allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata).and_return(worker_environment("linux"))

    described_class.new(step).setup

    refreshed = step.reload.details.fetch("target_fingerprints")
    expect(refreshed).not_to eq(stale_fingerprints)
    expect(refreshed.dig("metadata", "worker_environment", "capabilities")).to eq("os" => [ "linux" ])
    expect(refreshed.fetch("environment_fingerprint")).to match(/\A[0-9a-f]{64}\z/)
  end

  it "uses an overlay lower restored from the prepared archive on a fresh worker when enabled" do
    described_class.new(step).setup
    expect(snapshot.reload.prepared_workspace_archive).to be_attached

    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    enable_grader_fanout_overlay!
    allow(GithubAuthenticatedGit).to receive(:run).and_raise("unexpected remote fetch")
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount) do |lower_path:, mount_path:, log:|
      copy_tree(lower_path, mount_path)
      log.call("[immutable_source_checkout] overlay workspace mounted in spec")
      ImmutableSourceCheckoutOverlay::Result.new(
        true,
        nil,
        lower_path.to_s,
        mount_path.dirname.join(".#{mount_path.basename}.overlay", "upper").to_s,
        mount_path.dirname.join(".#{mount_path.basename}.overlay", "work").to_s,
        mount_path.to_s
      )
    end

    second_checkout = described_class.new(second_step)
    second_checkout.setup

    workspace_details = second_step.reload.details.fetch("immutable_source_workspace")
    expect(workspace_details).to include(
      "strategy" => "overlay",
      "mount_path" => second_checkout.path.to_s
    )
    expect(workspace_details.fetch("lower_path")).to include("/prepared-layers/storage-b/")
    expect(second_checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    expect(second_step.reload.details.fetch("prepare_cache")).to include(
      "status" => "archive_hit",
      "worker_storage_key" => "storage-b",
      "source_snapshot_sha" => main_sha
    )
  end

  # The fingerprint used to be written only where an archive was uploaded, and
  # most workflows restore rather than publish -- so in production 4 of 3,286
  # snapshots carried one and the dedupe below could never find anything to
  # reuse. It is a property of the prepare plan and this worker's capability
  # environment, known on every path.
  it "records the prepare fingerprint even when it restores instead of publishing" do
    described_class.new(step).setup
    published_fingerprint = snapshot.reload.prepare_fingerprint
    expect(published_fingerprint).to be_present

    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "storage-b\n")
    described_class.new(second_step).setup

    expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("archive_hit")
    expect(snapshot.reload.prepare_fingerprint).to eq(published_fingerprint)
  end

  # 89 archives published in one production day against 2 distinct dependency
  # closures: what the archive holds is named by the prepare fingerprint, not
  # by the revision, so a second revision attaches the published blob instead
  # of uploading another ~526 MB copy of it.
  it "reuses a published archive for another revision with the same prepare fingerprint" do
    described_class.new(step).setup
    first_blob = snapshot.reload.prepared_workspace_archive.blob
    expect(snapshot.prepare_fingerprint).to be_present

    feature_snapshot = WorkflowSourceSnapshots.record!(
      workflow: workflow,
      creator_step: creator_step,
      source_sha: feature_sha,
      source_ref: "refs/syrus/source-snapshots/runs/123",
      tree_sha: feature_tree_sha
    )
    feature_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 6,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => feature_snapshot.id }
    )
    allow(PreparedWorkspaceArchive).to receive(:publish!).and_call_original

    described_class.new(feature_step).setup

    expect(feature_snapshot.reload.prepare_fingerprint).to eq(snapshot.prepare_fingerprint)
    expect(feature_snapshot.prepared_workspace_archive.blob).to eq(first_blob)
    expect(PreparedWorkspaceArchive).not_to have_received(:publish!)
  end

  # The first grader on a host for a new snapshot found no local prepare cache
  # and nothing attached to the snapshot, and ran the full prepare -- minutes
  # of `bundle install` and `npm ci` the round's other graders on the host
  # waited for -- although the same dependency closure was already on the
  # host or published. feature.txt is the only difference between the two
  # snapshots, so they share the lockfile, the prepare plan and therefore the
  # prepare fingerprint.
  describe "a new snapshot with the same lockfiles" do
    let(:feature_snapshot) do
      WorkflowSourceSnapshots.record!(
        workflow: workflow,
        creator_step: creator_step,
        source_sha: feature_sha,
        source_ref: "refs/syrus/source-snapshots/runs/123",
        tree_sha: feature_tree_sha
      )
    end

    it "restores the archive another snapshot published instead of running prepare" do
      described_class.new(step).setup
      published = snapshot.reload.prepared_workspace_archive.blob
      link_grader_checkouts!
      feature_step = grader_step_for(feature_snapshot, position: 10)
      allow(ProcessRunner).to receive(:new).and_call_original

      checkout = described_class.new(feature_step)
      checkout.setup

      expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
      expect(feature_step.reload.details.fetch("prepare_cache")).to include(
        "status" => "fingerprint_hit",
        "reused_from" => "prepared_archive",
        "source_snapshot_id" => feature_snapshot.id,
        "prepare_fingerprint" => snapshot.prepare_fingerprint
      )
      expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
      expect(checkout.path.join("feature.txt")).to exist
      expect(checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
      # Other hosts' first graders find the closure attached to the snapshot.
      expect(feature_snapshot.reload.prepared_workspace_archive.blob).to eq(published)

      # The round's next grader on this host hits what this one stored.
      sibling = grader_step_for(feature_snapshot, position: 11)
      described_class.new(sibling).setup
      expect(sibling.reload.details.dig("prepare_cache", "status")).to eq("hit")
      expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
    end

    it "restores this host's prepared layer for the fingerprint instead of running prepare" do
      described_class.new(step).setup
      # An earlier grader on this host restored the first snapshot's archive,
      # which left the prepared layer for the fingerprint behind.
      use_worker_storage("storage-b")
      link_grader_checkouts!
      described_class.new(second_step).setup
      expect(second_step.reload.details.dig("prepare_cache", "status")).to eq("archive_hit")
      feature_step = grader_step_for(feature_snapshot, position: 10)
      allow(ProcessRunner).to receive(:new).and_call_original

      checkout = described_class.new(feature_step)
      checkout.setup

      expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
      expect(feature_step.reload.details.fetch("prepare_cache")).to include(
        "status" => "fingerprint_hit",
        "reused_from" => "prepared_layer",
        "worker_storage_key" => "storage-b"
      )
      expect(feature_step.details.dig("immutable_source_workspace", "lower_path"))
        .to include("/prepared-layers/storage-b/")
      expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
      expect(checkout.path.join("feature.txt")).to exist
      expect(checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    end

    # The publish dedupe attaches the archive already published for the
    # fingerprint, and the blob's metadata keeps naming the snapshot that built
    # it. The restore demanded that the metadata name the restoring snapshot,
    # so it rejected exactly the archives the dedupe attached and the grader
    # prepared from scratch.
    it "restores a deduplicated archive attached from another snapshot instead of rejecting it" do
      described_class.new(step).setup
      published = snapshot.reload.prepared_workspace_archive.blob
      # A grader that prepared the new snapshot on another host published it
      # through the dedupe.
      use_worker_storage("storage-c")
      described_class.new(grader_step_for(feature_snapshot, position: 10)).setup
      expect(feature_snapshot.reload.prepared_workspace_archive.blob).to eq(published)
      expect(published.metadata["source_snapshot_id"]).to eq(snapshot.id)

      use_worker_storage("storage-b")
      link_grader_checkouts!
      feature_step = grader_step_for(feature_snapshot, position: 11)
      allow(ProcessRunner).to receive(:new).and_call_original
      checkout = described_class.new(feature_step)
      checkout.setup

      expect(ProcessRunner).not_to have_received(:new).with(hash_including(kind: "prepare"))
      # Restored from the archive attached to the snapshot, not found again by
      # fingerprint after a rejection and a from-scratch checkout.
      expect(feature_step.reload.details.dig("prepare_cache", "status")).to eq("archive_hit")
      expect(sh("git -C #{checkout.path} rev-parse HEAD").strip).to eq(feature_sha)
      expect(checkout.path.join("feature.txt")).to exist
      expect(checkout.path.join(".syrus/deps/bundle/prepared.txt").read).to eq("ready\n")
    end

    # A prepare fingerprint covers the plan and the lockfiles, which a fork
    # shares with its upstream, but a layer or an archive is a whole checkout:
    # another repository's objects, refs and origin.
    describe "published by another repository with the same lockfiles" do
      let(:other_repository) do
        Factories.repository(user: user, owner: "other", name: "widgets", default_branch: "main", distributed_workflow_dag_enabled: true)
      end
      let(:other_workflow) do
        Workflow.create!(
          job: Factories.job_record(user: user, repository: other_repository, state: "running"),
          trigger_kind: "initial",
          state: "running"
        )
      end
      let(:other_snapshot) do
        WorkflowSourceSnapshots.record!(
          workflow: other_workflow,
          creator_step: Step.create!(workflow: other_workflow, kind: "grader_fanout", position: 0, state: "succeeded"),
          source_sha: main_sha,
          source_ref: "refs/heads/main",
          tree_sha: main_tree_sha
        )
      end

      it "does not link a prepared layer built from another repository" do
        described_class.new(grader_step_for(other_snapshot, position: 1)).setup
        use_worker_storage("storage-b")
        link_grader_checkouts!
        described_class.new(grader_step_for(other_snapshot, position: 2)).setup
        allow(ProcessRunner).to receive(:new).and_call_original

        checkout = described_class.new(step)
        checkout.setup

        expect(other_snapshot.reload.prepare_fingerprint).to eq(snapshot.reload.prepare_fingerprint)
        expect(step.reload.details.dig("prepare_cache", "status")).to eq("miss")
        expect(ProcessRunner).to have_received(:new).with(hash_including(kind: "prepare"))
        expect(sh("git -C #{checkout.path} config --get remote.origin.url").strip).to eq(repository.remote_url)
      end

      it "does not unpack an archive another repository published, even attached to this repository's snapshot" do
        described_class.new(grader_step_for(other_snapshot, position: 1)).setup
        foreign = other_snapshot.reload.prepared_workspace_archive.blob
        # As the dedupe attached by fingerprint alone, before it was scoped to
        # the repository.
        snapshot.update!(prepare_fingerprint: other_snapshot.prepare_fingerprint)
        snapshot.attach_prepared_workspace_archive(foreign)
        use_worker_storage("storage-b")
        link_grader_checkouts!
        allow(ProcessRunner).to receive(:new).and_call_original

        checkout = described_class.new(step)
        checkout.setup

        expect(step.reload.details.dig("prepare_cache", "status")).to eq("miss")
        expect(ProcessRunner).to have_received(:new).with(hash_including(kind: "prepare"))
        expect(sh("git -C #{checkout.path} config --get remote.origin.url").strip).to eq(repository.remote_url)
        layer = PreparedLayerCache.path_for(storage_key: "storage-b", fingerprint: other_snapshot.prepare_fingerprint)
        expect(layer).not_to exist
      end
    end
  end

  # One blob backing many snapshots means purging it with a workflow would
  # delete the archive the others still point at.
  it "detaches rather than purges a prepared archive another snapshot shares" do
    described_class.new(step).setup
    blob = snapshot.reload.prepared_workspace_archive.blob
    sharer = WorkflowSourceSnapshots.record!(
      workflow: workflow,
      creator_step: creator_step,
      source_sha: feature_sha,
      source_ref: "refs/syrus/source-snapshots/runs/123",
      tree_sha: feature_tree_sha
    )
    sharer.prepared_workspace_archive.attach(blob)

    snapshot.purge_prepared_workspace_archive!

    expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    expect(sharer.reload.prepared_workspace_archive).to be_attached
    expect(ActiveStorage::Blob.exists?(blob.id)).to be(true)

    sharer.purge_prepared_workspace_archive!

    expect(ActiveStorage::Blob.exists?(blob.id)).to be(false)
  end

  it "skips prepared archive upload when the archive exceeds the size cap" do
    stub_const("PreparedWorkspaceArchive::MAX_BYTES", 1)
    stub_const("ImmutableSourceCheckout::PREPARED_ARCHIVE_MAX_BYTES", 1)

    described_class.new(step).setup

    expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    expect(step.reload.details.fetch("prepare_cache")).to include("status" => "miss")
  end

  it "misses naturally when the prepare fingerprint changes" do
    described_class.new(step).setup
    first_cache_key = step.reload.details.dig("prepare_cache", "cache_key")
    changed_plan = RepoPrepPlan::Result.ok(
      source: ".syrus.yml",
      commands: [ "printf changed > prepared-by-new-fingerprint.txt" ]
    )
    allow(RepoPrepPlan).to receive(:for).and_call_original
    allow(RepoPrepPlan).to receive(:for).with(described_class.path_for(second_step)).and_return(changed_plan)

    described_class.new(second_step).setup

    second_cache_details = second_step.reload.details.fetch("prepare_cache")
    expect(second_cache_details["status"]).to eq("miss")
    expect(second_cache_details["cache_key"]).not_to eq(first_cache_key)
    expect(described_class.path_for(second_step).join("prepared-by-new-fingerprint.txt")).to exist
  end

  it "is cleaned up by the existing workflow workspace cleanup path" do
    checkout = described_class.new(step)
    checkout.setup
    step.update!(state: "succeeded")
    snapshot.prepared_workspace_archive.attach(
      io: StringIO.new("archive"),
      filename: "prepared.tar.gz",
      content_type: "application/gzip"
    )
    expect(snapshot.reload.prepared_workspace_archive).to be_attached

    workflow.cleanup_workspace!

    expect(WorkflowWorkspace.path_for(workflow)).not_to exist
    expect(WorkflowWorkspace.scratch_path_for(workflow)).not_to exist
    expect(described_class.path_for(step)).not_to exist
    expect(workflow.reload.cleaned_up_at).to be_present
    expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
  end

  it "classifies a missing source ref as infrastructure state" do
    snapshot.update!(source_ref: "refs/heads/missing")

    expect { described_class.new(step).setup }
      .to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) { |error|
        expect(error.cause).to be_a(GitRunner::GitError)
        expect(error.cause.command.join(" ")).to include(snapshot.source_ref)
      }
  end

  it "classifies fetch failures as infrastructure state" do
    git = GitRunner.new
    failure = GitRunner::GitError.new([ "fetch" ], 128, "network unavailable", kind: :transport_transient)
    allow(git).to receive(:run).and_call_original
    allow(git).to receive(:run).with("fetch", any_args).and_raise(failure)
    described_class.retry_sleeper = ->(_seconds) { }

    expect { described_class.new(step, git: git).setup }
      .to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) { |error| expect(error.cause).to equal(failure) }
  ensure
    described_class.retry_sleeper = nil
  end

  it "classifies a post-checkout SHA mismatch as infrastructure state" do
    git = GitRunner.new
    allow(git).to receive(:run).and_call_original
    FileUtils.mkdir_p(described_class.path_for(step).join(".git"))
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: anything).and_return("#{main_sha}\n", "different-sha\n")

    checkout = described_class.new(step, git: git)

    expect { checkout.setup }
      .to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) { |error|
        expect(error.message).to include(main_sha, "different-sha")
      }
  end

  it "refuses direct immutable checkout use when the distributed gate is off" do
    step
    Feature.find_by!(slug: "distributed_workflow_dag").update!(enabled: false)

    expect { described_class.new(step).setup }
      .to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
    expect(described_class.path_for(step)).not_to exist
  end

  def main_sha
    @main_sha ||= sh("git --git-dir=#{bare_remote_dir} rev-parse refs/heads/main").strip
  end

  def main_tree_sha
    @main_tree_sha ||= sh("git --git-dir=#{bare_remote_dir} rev-parse refs/heads/main^{tree}").strip
  end

  def feature_sha
    @feature_sha ||= sh("git --git-dir=#{bare_remote_dir} rev-parse refs/syrus/source-snapshots/runs/123").strip
  end

  def feature_tree_sha
    @feature_tree_sha ||= sh("git --git-dir=#{bare_remote_dir} rev-parse refs/syrus/source-snapshots/runs/123^{tree}").strip
  end

  def seed_remote(bare_path)
    Dir.mktmpdir("syrus-immutable-source-seed") do |seed|
      sh("git init -q -b main #{seed}")
      File.write(File.join(seed, "README.md"), "hello\n")
      File.write(File.join(seed, "CLAUDE.md"), "agent guide\n")
      File.symlink("CLAUDE.md", File.join(seed, "AGENTS.md"))
      # A recognized dependency lockfile keys the prepared layer by dependencies
      # rather than by source tree, so it is shared across revisions.
      File.write(File.join(seed, "Gemfile.lock"), "GEM\n")
      File.write(File.join(seed, ".syrus.yml"), <<~YAML)
        prepare:
          - mkdir -p "$BUNDLE_PATH" && printf 'ready\\n' > "$BUNDLE_PATH/prepared.txt"
      YAML
      # A lockfile names the prepare inputs, which is what lets one prepared
      # layer serve several revisions (PreparedWorkspaceArchive.prepare_fingerprint_for).
      File.write(File.join(seed, "Gemfile.lock"), "GEM\n  specs:\n")
      sh("git -C #{seed} add README.md CLAUDE.md AGENTS.md .syrus.yml Gemfile.lock")
      sh("git -C #{seed} commit -q -m 'initial' --author='Seed <s@e>'")
      sh("git -C #{seed} checkout -q -b feature")
      File.write(File.join(seed, "feature.txt"), "feature\n")
      sh("git -C #{seed} add feature.txt")
      sh("git -C #{seed} commit -q -m 'feature' --author='Seed <s@e>'")
      FileUtils.mkdir_p(bare_path.dirname)
      sh("git clone -q --bare #{seed} #{bare_path}")
      sh("git --git-dir=#{bare_path} update-ref refs/syrus/source-snapshots/runs/123 refs/heads/feature")
    end
  end

  def register_workspace_transport(url:, registered_url: nil)
    current_url = url
    transport = Object.new
    transport.define_singleton_method(:url) { current_url }
    transport.define_singleton_method(:env) { {} }
    transport.define_singleton_method(:register!) do
      current_url = registered_url if registered_url
    end
    Syrus::PluginRegistry.register_direct(:workspace_git_transport, Class.new do
      include Syrus::Plugin::WorkspaceGitTransport
      define_singleton_method(:available_for?) { |_repository| true }
      define_singleton_method(:build) { |repository:, user:| transport }
    end)
  end

  def register_workspace_transports(urls_by_repository_id)
    Syrus::PluginRegistry.register_direct(:workspace_git_transport, Class.new do
      include Syrus::Plugin::WorkspaceGitTransport
      define_singleton_method(:available_for?) { |repository| urls_by_repository_id.key?(repository.id) }
      define_singleton_method(:build) do |repository:, user:|
        url = urls_by_repository_id.fetch(repository.id)
        Object.new.tap do |transport|
          transport.define_singleton_method(:url) { url }
          transport.define_singleton_method(:env) { {} }
          transport.define_singleton_method(:register!) { nil }
        end
      end
    end)
  end

  def advance_remote_main(filename)
    Dir.mktmpdir("syrus-immutable-source-advance-main") do |seed|
      sh("git clone -q --branch main #{bare_remote_dir} #{seed}")
      File.write(File.join(seed, filename), "new base\n")
      sh("git -C #{seed} add #{filename}")
      sh("git -C #{seed} commit -q -m 'advance base' --author='Seed <s@e>'")
      sh("git -C #{seed} push -q origin HEAD:main")
      return sh("git -C #{seed} rev-parse HEAD").strip
    end
  end

  # Commits files to the remote's main branch. Call it before anything reads
  # main_sha, which the snapshot and the steps memoize.
  def commit_to_remote_main(files)
    Dir.mktmpdir("syrus-immutable-source-commit") do |seed|
      sh("git clone -q --branch main #{bare_remote_dir} #{seed}")
      files.each { |name, contents| File.write(File.join(seed, name), contents) }
      sh("git -C #{seed} add #{files.keys.join(' ')}")
      sh("git -C #{seed} commit -q -m 'add files' --author='Seed <s@e>'")
      sh("git -C #{seed} push -q origin HEAD:main")
    end
  end

  def update_remote_config(contents)
    Dir.mktmpdir("syrus-immutable-source-update") do |seed|
      sh("git clone -q #{bare_remote_dir} #{seed}")
      File.write(File.join(seed, ".syrus.yml"), contents)
      sh("git -C #{seed} add .syrus.yml")
      sh("git -C #{seed} commit -q -m 'update config' --author='Seed <s@e>'")
      sh("git -C #{seed} push -q origin HEAD:main")
    end
    @main_sha = nil
    @main_tree_sha = nil
    snapshot.update!(
      source_sha: main_sha,
      tree_sha: main_tree_sha
    )
  end

  def configure_uv_project
    Dir.mktmpdir("syrus-immutable-source-uv") do |seed|
      sh("git clone -q #{bare_remote_dir} #{seed}")
      File.write(File.join(seed, "pyproject.toml"), <<~TOML)
        [project]
        name = "relocated-venv-spec"
        version = "0.1.0"
        requires-python = ">=3.11"
        dependencies = []

        [dependency-groups]
        dev = ["pytest"]
      TOML
      File.write(File.join(seed, "test_relocation.py"), "def test_relocated():\n    assert True\n")
      File.write(File.join(seed, ".syrus.yml"), <<~YAML)
        prepare:
          - uv sync
          - printf '%s\\n' "$PWD" > relocation-path.txt
      YAML
      sh("cd #{Shellwords.escape(seed)} && uv lock -q")
      sh("git -C #{seed} add pyproject.toml uv.lock test_relocation.py .syrus.yml")
      sh("git -C #{seed} commit -q -m 'add uv fixture' --author='Seed <s@e>'")
      sh("git -C #{seed} push -q origin HEAD:main")
    end
    @main_sha = nil
    @main_tree_sha = nil
    snapshot.update!(source_sha: main_sha, tree_sha: main_tree_sha)
  end

  def enable_grader_fanout_overlay!
    allow(ImmutableSourceCheckoutOverlay).to receive(:capability).and_return(
      ImmutableSourceCheckoutOverlay::Capability.new(:direct, nil)
    )
    Feature.find_or_initialize_by(slug: "grader_fanout_overlay").tap do |feature|
      feature.category = "Operations"
      feature.name = "Grader fan-out overlay"
      feature.enabled = true
      feature.save!
    end
    allow(ImmutableSourceCheckoutOverlay).to receive(:capability).and_return(
      ImmutableSourceCheckoutOverlay::Capability.new(:direct, nil, {})
    )
  end

  # Grader checkouts as production workers build them: the overlay path is on,
  # but the mount is refused, so each checkout is a hard-link tree.
  def link_grader_checkouts!
    enable_grader_fanout_overlay!
    allow(ImmutableSourceCheckoutOverlay).to receive(:mount).and_return(
      ImmutableSourceCheckoutOverlay::Result.new(false, "overlayfs is not listed in /proc/filesystems", nil, nil, nil, nil)
    )
  end

  # Later checkouts run as if on another host: its own local prepare cache and
  # prepared layers, the same database and object storage.
  def use_worker_storage(key)
    File.write(File.join(@data_root, WorkerStorageIdentity::FILE_NAME), "#{key}\n")
  end

  def grader_step_for(source_snapshot, position:)
    Step.create!(
      workflow: source_snapshot.workflow,
      kind: "grader",
      position: position,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => source_snapshot.id }
    )
  end

  def copy_tree(source, destination)
    FileUtils.mkdir_p(destination)
    FileUtils.cp_r(
      Pathname.new(source).children.map(&:to_s),
      destination.to_s,
      preserve: true,
      dereference_root: false
    )
  end

  def checkout_manifest(root)
    root = Pathname.new(root)
    Dir.chdir(root) do
      Dir.glob("**/*", File::FNM_DOTMATCH)
        .reject { |path| path == "." || path.start_with?(".git/") }
        .sort
        .to_h do |relative_path|
          path = root.join(relative_path)
          payload = if path.symlink?
            "symlink:#{path.readlink}"
          elsif path.file?
            "file:#{Digest::SHA256.file(path).hexdigest}"
          elsif path.directory?
            "dir"
          else
            "other"
          end
          [ relative_path, payload ]
        end
    end
  end

  def materialization_log_for(run)
    run.job_logs.where(kind: "system").pluck(:chunk).find { |chunk| chunk.start_with?("[immutable_source_workspace]") }
  end

  def sh(cmd)
    out, err, status = Open3.capture3(
      { "GIT_AUTHOR_NAME" => "Seed", "GIT_AUTHOR_EMAIL" => "s@e",
        "GIT_COMMITTER_NAME" => "Seed", "GIT_COMMITTER_EMAIL" => "s@e" },
      cmd
    )
    raise "shell failed: #{cmd}\n#{out}\n#{err}" unless status.success?
    out
  end

  def worker_environment(os)
    {
      "capabilities" => { "os" => [ os ] },
      "runtime" => { "ruby_platform" => "#{os}-ruby" },
      "tool_versions" => { "ruby" => "ruby 3.4.10" }
    }
  end

  # Inspect the published path immediately after each destructive filesystem
  # operation, while the writer cannot yet repair a visibility gap.
  def observe_cache_publication(cache)
    sentinel = cache.path.join("sentinel.txt")
    operations = { FileUtils => %i[rm_rf rm_f], File => %i[rename unlink delete], Dir => %i[rmdir] }
    RSpec::Mocks.with_temporary_scope do
      operations.each do |receiver, methods|
        methods.each do |operation|
          allow(receiver).to receive(operation).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs).tap do
              expect(sentinel.read).to be_in([ "old\n", "new\n" ]), "invalid cache after #{operation} #{args.inspect}"
            end
          end
        end
      end
      yield
    end
  end

  def test_prepare_cache
    plan = RepoPrepPlan::Result.ok(
      source: ".syrus.yml",
      commands: [ "true" ]
    )
    described_class::PrepareCache.new(
      workflow: workflow,
      step: step,
      snapshot: snapshot,
      plan: plan,
      checkout_path: described_class.path_for(step),
      worker_storage_key: WorkerStorageIdentity.queue_key
    )
  end
end
