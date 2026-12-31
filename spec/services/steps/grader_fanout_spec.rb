require "rails_helper"
require "tmpdir"

RSpec.describe Steps::GraderFanout, :ci_only do
  let_it_be(:job)      { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:loop_id)  { SecureRandom.uuid }

  let(:collect_step) do
    Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 102,
      iteration: 1,
      loop_id: loop_id
    )
  end

  let(:step) do
    Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 101,
      iteration: 1,
      loop_id: loop_id,
      next_step_id: collect_step.id
    )
  end

  # The grader-conclusion cache tests refer to the fanout/collect steps by
  # these names.
  let(:fanout)  { step }
  let(:collect) { collect_step }

  let(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: step.iteration) }
  let(:handler) { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-grader-fanout") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    collect_step  # ensure the continuation step exists before the fanout step
    step          # and the fanout step itself

    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path, base_ref: "origin/main", branch_name: "syrus/direct-1")
    allow(handler).to receive(:workspace).and_return(fake_ws)

    # One shared GitRunner double: current_head_sha reads `rev-parse HEAD`
    # (drives the grader-conclusion cache) and changed_files reads
    # `diff --name-only` (drives the when_files_changed skip). Tests override the
    # diff behavior via stub_changed_files; the rev-parse stub persists.
    @git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(@git)
    allow(@git).to receive(:run).with("rev-parse", "HEAD", chdir: anything).and_return("abc123\n")
    allow(@git).to receive(:run).with("rev-parse", "origin/main", chdir: anything).and_return("base123\n")
    allow(@git).to receive(:run).with("rev-parse", "HEAD^{tree}", chdir: anything).and_return("tree123\n")
    allow(@git).to receive(:run).with("ls-files", chdir: anything).and_return("")
    allow(@git).to receive(:run).with("diff", "--name-only", anything, chdir: anything).and_return("")
    # Nested .syrus.yml discovery asks git which candidate directories are ignored.
    allow(@git).to receive(:run).with("check-ignore", "--stdin", "-z", chdir: anything, stdin_data: anything).and_return("")
    allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call("file://remote") }
    allow(@git).to receive(:run)
      .with("ls-remote", "file://remote", anything, chdir: anything, env: { "GIT_TERMINAL_PROMPT" => "0" })
      .and_return("")
    allow(@git).to receive(:run)
      .with("push", "file://remote", /\Aabc123:refs\/syrus\/source-snapshots\/runs\/\d+\z/, chdir: anything, env: { "GIT_TERMINAL_PROMPT" => "0" })
      .and_return("")
  end

  def write_config(contents)
    File.write(@ws_path.join(".syrus.yml"), contents)
  end

  it "captures the base SHA for collection on a worker without the workflow checkout" do
    write_config("grade:\n  steps: []\n")

    handler.call

    expect(workflow.reload.artifact(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY)).to eq("base123")
  end

  def write_grade_config(command)
    @ws_path.join(".syrus.yml").write(<<~YAML)
      grade:
        steps:
          - name: tests
            run: #{command}
    YAML
  end

  def record_prepared_workspace!(locally: true)
    plan = RepoPrepPlan.for(@ws_path)
    PreparedWorkspaceState.new(@ws_path).record!(plan.commands) if locally
    workflow.set_artifact!("prepared_workspace", {
      "source" => plan.source,
      "note" => plan.note,
      "guessed" => plan.guessed?,
      "commands" => plan.commands,
      "prepare_fingerprint" => PreparedWorkspaceArchive.prepare_fingerprint_for(plan),
      "prepared_at" => Time.current.iso8601
    }.compact)
  end

  def stub_changed_files(*files)
    allow(@git).to receive(:run).with("diff", "--name-only", anything, chdir: anything).and_return(files.join("\n"))
  end

  def current_fingerprint
    graph = TargetGraph::Compiler.compile(@ws_path)
    plan = TargetGraph::GradePlan.for(workspace_path: @ws_path, graph: graph)
    GraderConclusionCache.fingerprint_for_plan(
      LandingGraderPlan.effective(
        plan,
        trigger_kind: workflow.trigger_kind,
        iteration: run.iteration,
        repository: repository,
        job: job
      ),
      target_graph: graph
    )
  end

  # Steps::GraderFanout treats an iteration as code-changing when a non-grader
  # step at that iteration has a Run whose agent produced a diff.
  def code_changing_repair!(iteration: step.iteration)
    repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 100, iteration: iteration, loop_id: loop_id)
    repair.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, state: "succeeded",
      iteration: iteration, step_agent_diff: "diff --git a/app/models/job.rb b/app/models/job.rb\n+# repaired"
    )
    repair
  end

  def record_target_health(label, status: "passed", checked_at: 1.minute.ago, overrides: {})
    graph = TargetGraph::Compiler.compile(@ws_path)
    target = graph.target(TargetGraph::Label.parse(label))
    fingerprints = TargetGraph::Fingerprints.for_target(
      workspace_path: @ws_path,
      graph: graph,
      label: target.label
    )

    TargetHealthRecorder.record!(
      repository: job.repository,
      target_label: target.label.to_s,
      project_id: target.project_id,
      commit_sha: overrides.fetch(:commit_sha, "previous123"),
      input_fingerprint: overrides.fetch(:input_fingerprint, fingerprints.input_fingerprint),
      command_fingerprint: overrides.fetch(:command_fingerprint, fingerprints.command_fingerprint),
      environment_fingerprint: overrides.fetch(:environment_fingerprint, fingerprints.environment_fingerprint),
      status: status,
      checked_at: checked_at
    )
  end

  def enable_distributed_workflow_dag!
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    Feature.clear_enabled_cache!
    job.repository.update!(distributed_workflow_dag_enabled: true)
  end

  def live_capable_worker_queue!(queue_name, capabilities:, hostname:)
    ensure_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: hostname,
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: { "queues" => [ queue_name ], "capabilities" => capabilities },
      name: "#{hostname}:1",
      pid: rand(10_000),
      created_at: Time.current
    )
  end

  def create_mismatched_target_health_record!(label, fingerprints:, cached_environment:)
    parsed = TargetGraph::Label.parse(label)
    TargetHealthRecord.create!(
      repository: job.repository,
      target_label: label,
      project_id: parsed.package.presence || TargetGraph::ROOT_PROJECT_ID,
      commit_sha: "cached123",
      input_fingerprint: fingerprints.input_fingerprint,
      command_fingerprint: fingerprints.command_fingerprint,
      environment_fingerprint: Digest::SHA256.hexdigest(JSON.generate(cached_environment)),
      status: "passed",
      checked_at: 1.hour.ago,
      metadata: {
        "target_fingerprint_metadata" => fingerprints.metadata.deep_merge(
          "worker_environment" => cached_environment
        )
      }
    )
  end

  def worker_environment(os)
    {
      "capabilities" => { "os" => [ os ] },
      "runtime" => { "ruby_platform" => "#{os}-ruby" },
      "tool_versions" => { "ruby" => "ruby 3.4.10" }
    }
  end

  # --- when_files_changed skip (PR #41) ---------------------------------

  it "materializes graders without when_files_changed regardless of changed files" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader")
    expect(grader_steps.count).to eq(1)
    expect(grader_steps.first.details["name"]).to eq("rspec")
    expect(grader_steps.first.details["fanout_grader_count"]).to eq(1)
  end

  it "records target selection inputs for initial workflows so later CI repair can diagnose skipped targets" do
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/app
          when_files_changed: ["app/**/*.rb"]
        - name: docs-tests
          run: bin/check-docs
          when_files_changed: ["docs/**/*.md"]
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    expect(workflow.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY)).to contain_exactly(
      include("name" => "app-tests", "target_label" => "//:grade/app-tests", "affected" => true, "capabilities" => {}),
      include("name" => "docs-tests", "target_label" => "//:grade/docs-tests", "affected" => false, "capabilities" => {})
    )
    expect(step.reload.details[Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY]).to contain_exactly(
      include("name" => "app-tests", "target_label" => "//:grade/app-tests", "affected" => true, "capabilities" => {}),
      include("name" => "docs-tests", "target_label" => "//:grade/docs-tests", "affected" => false, "capabilities" => {})
    )
  end

  # Regression: pr_open's post-rebase validation failed a stacked child's
  # combined tree, and the repair branch's grade loop selected graders by the
  # child's own changes only. A failed grader those changes do not reach was
  # never run again, so the loop passed and the trailing pr_open would publish
  # the tree that had failed it.
  describe "inside a stack-base validation repair branch" do
    before do
      write_config(<<~YAML)
        grade:
          - name: app-tests
            run: bin/rspec spec/app
            when_files_changed: ["app/**/*.rb"]
          - name: migration-lint
            run: bin/check-migrations
            when_files_changed: ["db/**/*.rb"]
          - name: docs-tests
            run: bin/check-docs
            when_files_changed: ["docs/**/*.md"]
      YAML
      stub_changed_files("app/models/user.rb")
    end

    def record_validation_failure!(unverified:, replayed: true)
      detected_at = 2.minutes.ago
      workflow.set_artifact!(Steps::PrOpen::StackBaseValidationFailed::ARTIFACT, {
        "parent_ref" => "syrus/parent", "message" => "post-rebase validation failed",
        "unverified_graders" => unverified, "detected_at" => detected_at.iso8601
      })
      return unless replayed

      workflow.set_artifact!("stack_base_agent_rebase", { "parent_ref" => "syrus/parent", "resolved_at" => (detected_at + 30.seconds).iso8601 })
    end

    it "runs the graders the combined tree did not pass even when the child's changes do not select them" do
      record_validation_failure!(unverified: %w[migration-lint])

      handler.call

      expect(workflow.steps.where(kind: "grader").map { |grader| grader.details["name"] }).to contain_exactly("app-tests", "migration-lint")
      expect(step.reload.details[Steps::GraderFanout::SELECTION_EXPLANATIONS_ARTIFACT_KEY]).to include(
        include("name" => "migration-lint", "selected" => true, "explanation" => "post_rebase_validation_failure"),
        include("name" => "docs-tests", "selected" => false)
      )
    end

    it "selects by changed files alone until the repair branch has replayed the work" do
      record_validation_failure!(unverified: %w[migration-lint], replayed: false)

      handler.call

      expect(workflow.steps.where(kind: "grader").map { |grader| grader.details["name"] }).to contain_exactly("app-tests")
    end
  end

  it "records the CI-phase target set for landing workflows so main-only targets surface as a pre-merge delta" do
    write_config(<<~YAML)
      grade:
        - name: unit
          run: bin/rspec
          phases: [landing, ci]
        - name: e2e
          run: bin/e2e
          phases: [ci]
    YAML
    workflow.update!(trigger_kind: "auto_merge")
    stub_changed_files("app/models/user.rb")

    handler.call

    ci_set = workflow.reload.artifact(LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY)
    expect(ci_set["phase"]).to eq("ci")
    expect(ci_set["targets"]).to contain_exactly(
      include("name" => "unit", "target_label" => "//:grade/unit", "affected" => true, "target_fingerprints" => include("command_fingerprint")),
      include("name" => "e2e", "target_label" => "//:grade/e2e", "affected" => true)
    )
    # Landing also runs the required CI-phase target (LandingGraderPlan), so the
    # exact SHA is proven against it before merge.
    expect(workflow.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY).map { |e| e["name"] }).to contain_exactly("unit", "e2e")
  end

  # Regression: the CI-phase manifest, the selection record and the
  # target-health checks each fingerprinted every target from scratch, so a
  # production fan-out hashed the repository a few hundred times -- three to
  # four minutes per landing round before a grader Step existed.
  it "hashes each workspace file once across every fingerprint the fan-out computes" do
    write_config(<<~YAML)
      grade:
        - name: unit
          run: bin/rspec
          phases: [landing, ci]
        - name: lint
          run: bin/lint
          phases: [landing, ci]
        - name: e2e
          run: bin/e2e
          phases: [ci]
    YAML
    @ws_path.join("app/models").mkpath
    @ws_path.join("app/models/user.rb").write("class User; end\n")
    allow(@git).to receive(:run).with("ls-files", chdir: anything).and_return(".syrus.yml\napp/models/user.rb\n")
    workflow.update!(trigger_kind: "auto_merge")
    stub_changed_files("app/models/user.rb")
    hashed = Hash.new(0)
    allow(Digest::SHA256).to receive(:file).and_wrap_original do |original, path|
      hashed[path.to_s] += 1
      original.call(path)
    end

    handler.call

    expect(workflow.reload.artifact(LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY)["targets"].pluck("name")).to match_array(%w[unit lint e2e])
    expect(hashed).to include(@ws_path.join("app/models/user.rb").to_s => 1, @ws_path.join(".syrus.yml").to_s => 1)
    expect(hashed.values).to all(eq(1))
  end

  # A suite too slow or too red to gate a landing on (e2e here) opts out of
  # landing parity: landing does not run it, and the gate names it as a
  # post-merge delta rather than blocking on a missing landing result.
  it "leaves a grader that opted out of landing parity to main grading" do
    write_config(<<~YAML)
      grade:
        - name: unit
          run: bin/rspec
          phases: [landing, ci]
        - name: e2e
          run: bin/e2e
          phases: [ci]
          metadata:
            landing_parity: false
    YAML
    workflow.update!(trigger_kind: "auto_merge")
    stub_changed_files("app/models/user.rb")

    handler.call

    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY).map { |e| e["name"] }).to contain_exactly("unit")
    ci_set = workflow.artifact(LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY)
    expect(ci_set["targets"]).to include(include("name" => "e2e", "affected" => true, "required" => false))
    manifest = {
      "head_sha" => "abc123",
      "targets" => [ { "name" => "unit", "target_label" => "//:grade/unit", "outcome" => GraderOutcome::PASSED,
                       "required" => true, "has_evidence" => true } ],
      "ci_phase_target_set" => ci_set
    }
    expect(LandingValidationManifest.verify(manifest, expected_sha: "abc123")).to be_ok
    expect(LandingValidationManifest.ci_delta(manifest).map { |d| d["name"] }).to eq([ "e2e" ])
  end

  it "does not record a CI-phase target set for non-landing workflows" do
    write_config(<<~YAML)
      grade:
        - name: unit
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    expect(workflow.reload.artifact(LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY)).to be_nil
  end

  it "records target capabilities in selection artifacts, materialized Step details, and fanout logs" do
    write_config(<<~YAML)
      grade:
        - name: ios-tests
          run: xcodebuild test
          when_files_changed: ["ios/**/*"]
          metadata:
            artifact_outputs:
              - artifact: build/syrus/MobileApp.xcresult
                format: xcresult
          capabilities:
            os: macos
        - name: backend-tests
          run: bin/rspec
          when_files_changed: ["app/**/*.rb"]
          capabilities:
            os: linux
    YAML
    stub_changed_files("ios/App/View.swift", "app/models/user.rb")

    handler.call

    selections = workflow.reload.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY)
    expect(selections).to include(
      include(
        "name" => "ios-tests",
        "target_label" => "//:grade/ios-tests",
        "capabilities" => { "os" => [ "macos" ] }
      ),
      include(
        "name" => "backend-tests",
        "target_label" => "//:grade/backend-tests",
        "capabilities" => { "os" => [ "linux" ] }
      )
    )

    materialized = workflow.steps.where(kind: "grader").index_by { |grader_step| grader_step.details["name"] }
    expect(materialized.fetch("ios-tests").details).to include(
      "artifact_outputs" => [ { "artifact" => "build/syrus/MobileApp.xcresult", "format" => "xcresult" } ],
      "capabilities" => { "os" => [ "macos" ] },
      "required_capabilities" => { "os" => [ "macos" ] }
    )
    expect(materialized.fetch("backend-tests").details).to include(
      "capabilities" => { "os" => [ "linux" ] },
      "required_capabilities" => { "os" => [ "linux" ] }
    )
    log_text = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(log_text).to include("selected ios-tests")
    expect(log_text).to include("[//:grade/ios-tests] capabilities: os=macos")
    expect(log_text).to include("selected backend-tests")
    expect(log_text).to include("[//:grade/backend-tests] capabilities: os=linux")
  end

  it "records a capability escalation warning when Linux-planned implementation touched an iOS target" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "linux" ] },
      planned_execution_source: "defaulted"
    )
    write_config(<<~YAML)
      grade:
        - name: ios-tests
          run: xcodebuild test
          when_files_changed: ["ios/**/*"]
          capabilities:
            os: macos
        - name: backend-tests
          run: bin/rspec
          when_files_changed: ["app/**/*.rb"]
          capabilities:
            os: linux
    YAML
    stub_changed_files("ios/App/View.swift")

    handler.call

    warning = workflow.workflow_warnings.find_by!(kind: "implementation_capability_escalation")
    expect(warning).to have_attributes(severity: "high", step: step)
    expect(warning.evidence).to include(
      "planned_capabilities" => { "os" => [ "linux" ] },
      "required_capabilities" => { "os" => [ "macos" ] }
    )
    expect(warning.evidence.dig("most_constrained_target", "target_label")).to eq("//:grade/ios-tests")
    expect(warning.suggested_prompt).to include("Do not move a mutable workspace across platforms")
  end

  it "does not warn when macOS primary placement covers mixed iOS and backend target changes" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "inferred"
    )
    write_config(<<~YAML)
      grade:
        - name: ios-tests
          run: xcodebuild test
          when_files_changed: ["ios/**/*"]
          capabilities:
            os: macos
        - name: backend-tests
          run: bin/rspec
          when_files_changed: ["app/**/*.rb"]
          capabilities:
            os: linux
    YAML
    stub_changed_files("ios/App/View.swift", "app/models/user.rb")

    handler.call

    expect(workflow.workflow_warnings.where(kind: "implementation_capability_escalation")).to be_empty
    expect(workflow.steps.where(kind: "grader").map { |grader_step| grader_step.details["name"] }).to contain_exactly("ios-tests", "backend-tests")
  end

  it "routes a mixed iOS/backend workflow through macOS primary work and target-specific grader workers" do
    enable_distributed_workflow_dag!
    primary_requirements = { "os" => [ "macos" ] }
    ios_requirements = { "os" => [ "macos" ] }
    workflow.update!(
      planned_execution_capabilities: primary_requirements,
      planned_execution_source: "explicit",
      worker_storage_key: "storage-mac"
    )
    write_config(<<~YAML)
      grade:
        - name: ios-tests
          run: bin/fake-ios-test
          when_files_changed: ["ios/**/*"]
          capabilities:
            os: macos
        - name: backend-tests
          run: bin/fake-backend-test
          when_files_changed: ["app/**/*"]
    YAML
    stub_changed_files("ios/App/View.swift", "app/models/user.rb")
    allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata).and_return(worker_environment("macos"))

    graph = TargetGraph::Compiler.compile(@ws_path)
    backend_fingerprints = TargetGraph::Fingerprints.for_target(
      workspace_path: @ws_path,
      graph: graph,
      label: TargetGraph::Label.parse("//:grade/backend-tests")
    )
    create_mismatched_target_health_record!(
      "//:grade/backend-tests",
      fingerprints: backend_fingerprints,
      cached_environment: worker_environment("macos")
    )

    live_capable_worker_queue!("runs-macos-arm64", capabilities: ios_requirements, hostname: "mac-worker")
    live_capable_worker_queue!("runs", capabilities: { "os" => [ "linux" ] }, hostname: "linux-worker")

    implement_step = Step.create!(
      workflow: workflow,
      kind: "implement",
      position: 50,
      placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
    )
    implement_run = implement_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    expect(RunQueueResolver.resolve(run: implement_run)).to have_attributes(
      queue_name: "runs-macos-arm64",
      requirements: primary_requirements
    )

    handler.call

    graders = workflow.steps.where(kind: "grader").order(:position).index_by { |grader| grader.details.fetch("name") }
    ios = graders.fetch("ios-tests")
    backend = graders.fetch("backend-tests")
    expect(workflow.workflow_warnings.where(kind: "implementation_capability_escalation")).to be_empty
    expect(collect.reload.depends_on_step_ids).to contain_exactly(ios.id, backend.id)
    expect(collect.dependencies_settled?).to be(false)

    expect(ios).to have_attributes(placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
    expect(backend).to have_attributes(placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
    expect(ios.details).to include("required_capabilities" => ios_requirements)
    expect(backend.details).to include("required_capabilities" => {})
    expect(ios.details.dig("target_fingerprints", "metadata", "worker_environment", "capabilities")).to eq(ios_requirements)
    expect(backend.details.dig("target_fingerprints", "metadata", "worker_environment", "capabilities")).to eq("os" => [ "linux" ])

    expect(RunQueueResolver.resolve(run: ios.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider))).to have_attributes(
      queue_name: "runs-macos-arm64",
      requirements: ios_requirements
    )
    expect(RunQueueResolver.resolve(run: backend.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider))).to have_attributes(
      queue_name: "runs",
      requirements: { "os" => [ "linux" ] }
    )

    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_FORCED_ARTIFACT_KEY)).to include(
      include(
        "name" => "backend-tests",
        "target_label" => "//:grade/backend-tests",
        "reason" => include("environment/capability mismatch")
      )
    )
    expect(workflow.artifact(Steps::GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY)).to eq([])

    ios.update_columns(state: "succeeded", started_at: 10.seconds.ago, finished_at: 3.seconds.ago)
    expect(collect.reload.dependencies_settled?).to be(false)
    backend.update_columns(state: "succeeded", started_at: 9.seconds.ago, finished_at: 2.seconds.ago)
    expect(collect.reload.dependencies_settled?).to be(true)

    collect_run = collect.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: collect.iteration)
    collect_handler = Steps::GraderCollect.new(collect_run)
    allow(collect_handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, path: @ws_path, base_ref: "origin/main"))
    allow(@git).to receive(:run).with("rev-parse", "origin/main", chdir: @ws_path.to_s).and_return("base123\n")

    expect { collect_handler.call }.not_to raise_error
    expect(workflow.reload.artifact("iterations").first).to include(
      include("name" => "ios-tests", "status" => "passed"),
      include("name" => "backend-tests", "status" => "passed")
    )
  end

  it "does not warn when macOS primary placement has Linux grader coverage for an equally constrained target" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "inferred"
    )
    write_config(<<~YAML)
      grade:
        - name: ios-tests
          run: xcodebuild test
          when_files_changed: ["ios/**/*"]
          capabilities:
            os: macos
        - name: linux-package
          run: bin/linux-package
          when_files_changed: ["linux/**/*"]
          capabilities:
            os: linux
    YAML
    stub_changed_files("ios/App/View.swift", "linux/package.sh")

    handler.call

    expect(workflow.workflow_warnings.where(kind: "implementation_capability_escalation")).to be_empty
  end

  it "rejects target capability dimensions that are not valid admission requirements" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "inferred"
    )
    write_config(<<~YAML)
      grade:
        - name: ios-tests
          run: xcodebuild test
          when_files_changed: ["ios/**/*"]
          capabilities:
            os: macos
            arch: arm64
        - name: macos-x64-package
          run: bin/macos-x64-package
          when_files_changed: ["macos-x64/**"]
          capabilities:
            os: macos
            arch: x86_64
    YAML
    stub_changed_files("ios/App/View.swift", "macos-x64/package.sh")

    expect { handler.call }
      .to raise_error(Steps::Base::StepFailed, /forbidden keys: arch.*Only os is permitted/)
  end

  it "carries a resolved grader display_name onto both the materialized Step and the target selection entries" do
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/app
          display_name: "App suite"
        - name: docs-tests
          run: bin/check-docs
          when_files_changed: ["docs/**/*.md"]
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    grader_step = workflow.steps.find_by!(kind: "grader")
    expect(grader_step.details["display_name"]).to eq("App suite")

    expect(workflow.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY)).to contain_exactly(
      include("name" => "app-tests", "display_name" => "App suite"),
      include("name" => "docs-tests", "display_name" => nil)
    )
  end

  it "retries transient step materialization deadlocks" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    calls = 0
    allow(Step).to receive(:transaction).and_wrap_original do |original, *args, &block|
      calls += 1
      raise ActiveRecord::Deadlocked, "deadlock" if calls == 1

      original.call(*args, &block)
    end

    handler.call

    expect(calls).to eq(2)
    expect(workflow.steps.where(kind: "grader").count).to eq(1)
  end

  it "does not publish grader steps when the execution is terminalized before materialization" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    terminalized = false
    allow(handler).to receive(:heartbeat!).and_wrap_original do |original, *args|
      unless terminalized
        terminalized = true
        now = Time.current
        run.update_columns(state: "failed", finished_at: now)
        step.update_columns(state: "failed", finished_at: now)
        workflow.update_columns(state: "failed", finished_at: now)
      end

      original.call(*args)
    end

    handler.call

    expect(workflow.steps.where(kind: "grader")).to be_empty
    expect(collect_step.reload.position).to eq(102)
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
      "[grader_fanout] materialization skipped because execution is already terminal"
    )
  end

  it "keeps materialized grader Steps pinned and detail-compatible when the distributed gate is off" do
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    grader_step = workflow.steps.find_by!(kind: "grader")
    expect(grader_step.placement_policy).to eq(Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE)
    expect(grader_step.details).not_to include(
      "projected_target_label",
      "projected_target_fingerprint",
      "projected_resource_key",
      "barrier_group",
      "barrier_labels",
      "source_snapshot_id",
      "source_snapshot"
    )
    expect(workflow.source_snapshots).to be_empty
  end

  it "records immutable placement and descriptive DAG metadata for materialized graders when distributed workflows are enabled" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    record_prepared_workspace!

    handler.call

    grader_step = workflow.steps.find_by!(kind: "grader")
    snapshot = workflow.source_snapshots.first
    expect(grader_step.placement_policy).to eq(Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
    expect(grader_step.details).to include(
      "projected_target_label" => "//:grade/rspec",
      "projected_resource_key" => "target://:grade/rspec",
      "barrier_group" => "workflow:#{workflow.id}:loop:#{loop_id}:iteration:1:grader_collect",
      "barrier_labels" => [ "grader_collect" ],
      "source_snapshot_id" => snapshot.id
    )
    expect(grader_step.details["projected_target_fingerprint"]).to match(/\A[0-9a-f]{64}\z/)
    expect(grader_step.details["source_snapshot"]).to include(
      "id" => snapshot.id,
      "source_sha" => "abc123",
      "source_ref" => "refs/syrus/source-snapshots/runs/#{run.id}",
      "tree_sha" => "tree123"
    )
    expect(snapshot.reload.prepared_workspace_archive).to be_attached
    expect(snapshot.prepared_workspace_archive.blob.metadata).to include(
      "workflow_id" => workflow.id,
      "source_snapshot_id" => snapshot.id,
      "source_sha" => "abc123",
      "tree_sha" => "tree123",
      "prepare_source" => ".syrus.yml"
    )
  end

  it "projects legacy graders as parallel siblings behind a collect barrier when distributed workflows are enabled" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
        - name: lint
          run: bin/rubocop
    YAML

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position).to_a
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[rspec lint])
    expect(step.reload.next_step_id).to eq(grader_steps.first.id)
    expect(grader_steps.map(&:next_step_id)).to eq([ collect.id, collect.id ])
    expect(grader_steps.map(&:depends_on_step_ids)).to eq([ [ step.id ], [ step.id ] ])
    expect(collect.reload.depends_on_step_ids).to eq(grader_steps.map(&:id))
  end

  it "falls back to pinned serial in-workflow grading until distributed workflows are enabled" do
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
        - name: lint
          run: bin/rubocop
    YAML

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position).to_a
    expect(grader_steps.map(&:placement_policy)).to eq([
      Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE,
      Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
    ])
    expect(grader_steps.map { |s| s.details["source_snapshot_id"] }).to all(be_nil)
    expect(workflow.source_snapshots).to be_empty
    expect(step.reload.next_step_id).to eq(grader_steps.first.id)
    expect(grader_steps.first.next_step_id).to eq(grader_steps.second.id)
    expect(grader_steps.second.next_step_id).to eq(collect.id)
    expect(collect.reload.depends_on_step_ids).to eq(grader_steps.map(&:id))
  end

  it "publishes a remote source ref as fallback when the prepared workspace archive succeeds" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    record_prepared_workspace!

    expect(@git).to receive(:run)
      .with("push", "file://remote", /\Aabc123:refs\/syrus\/source-snapshots\/runs\/\d+\z/, chdir: anything, env: { "GIT_TERMINAL_PROMPT" => "0" })
      .and_return("")

    handler.call

    snapshot = workflow.source_snapshots.sole
    expect(snapshot.prepared_workspace_archive).to be_attached
    expect(snapshot.source_ref).to match(%r{\Arefs/syrus/source-snapshots/runs/\d+\z})
    expect(workflow.steps.find_by!(kind: "grader").details["source_snapshot"]).to include(
      "source_ref" => snapshot.source_ref
    )
  end

  it "does not publish a prepared archive when only the workflow artifact claims preparation" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      prepare:
        - bundle install
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    record_prepared_workspace!(locally: false)

    handler.call

    expect(workflow.source_snapshots.sole.prepared_workspace_archive).not_to be_attached
  end

  it "lets a retried prepare unblock the prepared-workspace archive that an earlier failed attempt had vetoed" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    # Simulate an earlier, failed prepare attempt on this same Workflow --
    # RetryFailedStepEnqueuer reopens and reuses the same Workflow record for
    # a retry, so this stale artifact would otherwise survive into the
    # now-successful attempt and permanently veto archive reuse (see
    # Steps::GraderFanout#prepared_workspace_matches_current_plan?).
    workflow.update!(artifacts: (workflow.artifacts || {}).merge(
      "prepare_failure" => { "command" => "bundle install", "exit_status" => 5 }
    ))

    prepare_step = Step.create!(workflow: workflow, kind: "prepare", position: 1)
    prepare_run = prepare_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
    prepare_handler = Steps::Prepare.new(prepare_run)
    allow(prepare_handler).to receive(:workspace).and_return(
      instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    )

    prepare_handler.call
    expect(workflow.reload.artifact("prepare_failure")).to be_nil

    handler.call

    snapshot = workflow.source_snapshots.sole
    expect(snapshot.prepared_workspace_archive).to be_attached
  end

  it "publishes a source-snapshot ref when the prepared archive is unavailable" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    expect(@git).to receive(:run)
      .with("push", "file://remote", /\Aabc123:refs\/syrus\/source-snapshots\/runs\/\d+\z/, chdir: anything, env: { "GIT_TERMINAL_PROMPT" => "0" })
      .and_return("")

    handler.call

    snapshot = workflow.source_snapshots.sole
    expect(snapshot.source_ref).to match(%r{\Arefs/syrus/source-snapshots/runs/\d+\z})
  end

  it "does not expose grader steps until the source snapshot ref is durable" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    expect(@git).to receive(:run)
      .with("push", "file://remote", /\Aabc123:refs\/syrus\/source-snapshots\/runs\/\d+\z/, chdir: anything, env: { "GIT_TERMINAL_PROMPT" => "0" })
      .ordered
      .and_raise(GitRunner::GitError.new([ "push" ], 128, "authentication failed"))
    expect(@git).to receive(:run)
      .with("push", "file://remote", /\Aabc123:refs\/syrus\/source-snapshots\/runs\/\d+\z/, chdir: anything, env: { "GIT_TERMINAL_PROMPT" => "0" })
      .ordered
      .and_return("")

    expect { handler.call }
      .to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) { |error| expect(error.cause).to be_a(GitRunner::GitError) }
    expect(workflow.steps.where(kind: "grader")).to be_empty

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    expect(workflow.source_snapshots.count).to eq(1)
  end

  it "republishes the source snapshot when retrying an already-materialized fanout" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    published = {}
    allow(@git).to receive(:run).with("push", "file://remote", anything, any_args) do |_, _, refspec, *|
      sha, ref = refspec.split(":", 2)
      published[ref] = sha
      ""
    end

    handler.call
    snapshot = workflow.source_snapshots.sole
    expect(published).to include(snapshot.source_ref => snapshot.source_sha)
    grader = workflow.steps.where(kind: "grader").sole

    published.clear
    handler.call

    expect(published).to include(snapshot.source_ref => snapshot.source_sha)
    expect(workflow.steps.where(kind: "grader").sole).to eq(grader)
  end

  it "reuses the current workflow source snapshot for all materialized graders when distributed workflows are enabled" do
    Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
        - name: lint
          run: bin/rubocop
    YAML

    handler.call

    snapshot_ids = workflow.steps.where(kind: "grader").order(:position).map { |s| s.details["source_snapshot_id"] }
    expect(snapshot_ids).to eq([ workflow.source_snapshots.sole.id, workflow.source_snapshots.sole.id ])
  end

  it "uses review-phase graders on the first implementation validation pass" do
    write_config(<<~YAML)
      grade:
        - name: smoke
          run: bin/smoke
          phases: [review]
        - name: rspec
          run: bin/rspec
          phases: [landing]
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["name"]).to eq("smoke")
    expect(details["command"]).to eq("bin/smoke")
    expect(details["phase"]).to eq("review")
    expect(details["configured_phases"]).to eq([ "review" ])
  end

  it "uses landing-phase graders for landing validations" do
    workflow.update!(trigger_kind: "auto_merge")
    write_config(<<~YAML)
      grade:
        - name: smoke
          run: bin/smoke
          phases: [review]
        - name: rspec
          run: bin/rspec
          phases: [landing]
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["name"]).to eq("rspec")
    expect(details["command"]).to eq("bin/rspec")
    expect(details["phase"]).to eq("landing")
  end

  # GraderFailFast reads the marker from the grader Step, against the phase
  # the round runs in.
  it "carries a grader's fail_fast phases onto its Step" do
    write_config(<<~YAML)
      grade:
        - name: consistency
          run: bin/consistency
          fail_fast: [landing]
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    graders = workflow.steps.where(kind: "grader").index_by { |step| step.details["name"] }
    expect(graders.fetch("consistency").details).to include(GraderFailFast::PHASES_KEY => [ "landing" ], "phase" => "review")
    expect(graders.fetch("rspec").details[GraderFailFast::PHASES_KEY]).to be_nil
    # A review round keeps every grader's evidence.
    expect(graders.values.map { |step| GraderFailFast.marked?(step) }).to all(be(false))
  end

  it "marks a fail_fast grader of a landing round" do
    workflow.update!(trigger_kind: "auto_merge")
    write_config(<<~YAML)
      grade:
        - name: consistency
          run: bin/consistency
          fail_fast: [landing]
    YAML

    handler.call

    expect(GraderFailFast.marked?(workflow.steps.find_by!(kind: "grader"))).to be(true)
  end

  it "uses only changed-file-matching unland graders" do
    run
    workflow.update_column(:trigger_kind, "unland")
    stub_changed_files("app/models/job.rb")
    write_config(<<~YAML)
      grade:
        - name: ruby-smoke
          run: bin/ruby-smoke
          phases: [unland]
          when_files_changed: [app/**/*.rb]
        - name: frontend-smoke
          run: npm run typecheck
          phases: [unland]
          when_files_changed: [app/frontend/**/*.ts]
    YAML

    handler.call

    grader = workflow.steps.find_by!(kind: "grader")
    expect(grader.details).to include("name" => "ruby-smoke", "phase" => "unland")
  end

  it "fails an unland validation when no grader is configured for the phase" do
    run
    workflow.update_column(:trigger_kind, "unland")
    write_config(<<~YAML)
      grade:
        - name: review-smoke
          run: bin/review-smoke
          phases: [review]
    YAML

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      /unland validation selected no required grader/
    )
    expect(step.reload.details["grader_fanout_outcome"]).to eq("unland_required_grader_unavailable")
  end

  it "fails an unland validation when changed-file filtering selects no required grader" do
    run
    workflow.update_column(:trigger_kind, "unland")
    stub_changed_files("README.md")
    write_config(<<~YAML)
      grade:
        - name: ruby-smoke
          run: bin/ruby-smoke
          phases: [unland]
          when_files_changed: [app/**/*.rb]
        - name: advisory
          run: bin/advisory
          phases: [unland]
          required: false
    YAML

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      /unland validation selected no required grader/
    )
    expect(step.reload.details["grader_fanout_outcome"]).to eq("unland_required_grader_unavailable")
  end

  it "uses landing-phase graders for speculative landing validations" do
    workflow.update!(trigger_kind: "landing_validation")
    write_config(<<~YAML)
      grade:
        - name: smoke
          run: bin/smoke
          phases: [review]
        - name: rspec
          run: bin/rspec
          phases: [landing]
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["name"]).to eq("rspec")
    expect(details["command"]).to eq("bin/rspec")
    expect(details["phase"]).to eq("landing")
  end

  it "computes changed files from the predicted base for speculative landing validations" do
    workflow.update!(trigger_kind: "landing_validation")
    workflow.set_artifact!("predicted_base_sha", "predicted-base")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          when_files_changed:
            - app/**/*.rb
    YAML

    expect(@git).to receive(:run)
      .with("diff", "--name-only", "predicted-base...HEAD", chdir: @ws_path.to_s)
      .and_return("app/models/job.rb\n")

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
      "computing affected landing targets from predicted base predict"
    )
  end

  it "computes auto-merge affected targets from the current mergeability base" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "current-base-sha")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          when_files_changed:
            - app/**/*.rb
    YAML

    expect(@git).to receive(:run)
      .with("diff", "--name-only", "current-base-sha...HEAD", chdir: @ws_path.to_s)
      .and_return("app/models/job.rb\n")

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("computing affected landing targets from current base current")
    expect(chunks).to include("selected rspec (own source scope matched a changed file) [//:grade/rspec]")
  end

  it "keeps unaffected required landing targets skipped when target health is missing" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "current-base-sha")
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/app
          required: true
          when_files_changed:
            - app/**
        - name: docs-tests
          run: bin/check-docs
          required: true
          when_files_changed:
            - docs/**
    YAML
    stub_changed_files("app/models/job.rb")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[app-tests])
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_FORCED_ARTIFACT_KEY)).not_to include(
      include("name" => "docs-tests")
    )
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to match(/skipped \d+ unaffected target\(s\): [^\n]*docs-tests/)
  end

  it "does not consult target health for an unaffected required landing target" do
    workflow.update!(trigger_kind: "auto_merge")
    job.update!(mergeability_base_sha: "current-base-sha")
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/app
          required: true
          when_files_changed:
            - app/**
        - name: docs-tests
          run: bin/check-docs
          required: true
          when_files_changed:
            - docs/**
    YAML
    stub_changed_files("app/models/job.rb")
    record_target_health("//:grade/docs-tests", status: "passed")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[app-tests])
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY)).to eq([])
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to match(/skipped \d+ unaffected target\(s\): [^\n]*docs-tests/)
  end

  it "computes merge-train affected targets from the built integration base" do
    workflow.update!(trigger_kind: "merge_train")
    workflow.set_artifact!("merge_train_base_sha", "train-base-sha")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          when_files_changed:
            - app/**/*.rb
    YAML

    expect(@git).to receive(:run)
      .with("diff", "--name-only", "train-base-sha...HEAD", chdir: @ws_path.to_s)
      .and_return("app/models/job.rb\n")

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
      "computing affected landing targets from current base train-b"
    )
  end

  it "uses explicit CI-phase graders for CI failure validations" do
    workflow.update!(trigger_kind: "ci_failure")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          phases: [landing]
        - name: rspec-ci
          run: RUN_CI_ONLY_SPECS=true bin/rspec
          phases: [ci]
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["name"]).to eq("rspec-ci")
    expect(details["command"]).to eq("RUN_CI_ONLY_SPECS=true bin/rspec")
    expect(details["phase"]).to eq("ci")
  end

  it "expands a legacy ci command into a CI-phase grader" do
    workflow.update!(trigger_kind: "main_grader")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          ci: bin/rspec-ci
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["name"]).to eq("rspec-ci")
    expect(details["command"]).to eq("bin/rspec-ci")
    expect(details["phase"]).to eq("ci")
    expect(details["legacy_ci_command"]).to be true
    expect(details["legacy_source_grader"]).to eq("rspec")
  end

  it "uses all-phase graders for main branch graders when no CI-specific grader is configured" do
    workflow.update!(trigger_kind: "main_grader")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["command"]).to eq("bin/rspec")
    expect(details["phase"]).to eq("ci")
  end

  it "selects main branch grader targets affected since the previous main SHA" do
    workflow.update!(trigger_kind: "main_grader")
    workflow.set_artifact!("previous_main_sha", "oldmain123")
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/models
          when_files_changed:
            - "app/**"
        - name: docs-tests
          run: bin/check-docs
          when_files_changed:
            - "docs/**"
    YAML
    expect(@git).to receive(:run)
      .with("diff", "--name-only", "oldmain123...HEAD", chdir: @ws_path.to_s)
      .and_return("app/models/job.rb\n")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq([ "app-tests" ])
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("computing affected targets from previous main SHA oldmain")
    expect(chunks).to include("selected app-tests (own source scope matched a changed file) [//:grade/app-tests]")
    expect(chunks).to match(/skipped \d+ unaffected target\(s\): [^\n]*docs-tests/)
  end

  it "runs all main branch grader targets when no previous main SHA exists" do
    workflow.update!(trigger_kind: "main_grader")
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/models
          when_files_changed:
            - "app/**"
        - name: docs-tests
          run: bin/check-docs
          when_files_changed:
            - "docs/**"
    YAML

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[app-tests docs-tests])
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("no previous main SHA recorded; baseline target health will run every configured grader")
    expect(chunks).to include("selected app-tests (baseline main target health has no previous SHA) [//:grade/app-tests]")
    expect(chunks).to include("selected docs-tests (baseline main target health has no previous SHA) [//:grade/docs-tests]")
  end

  it "does not reuse target health or cached grader conclusions during broad main branch sweeps" do
    workflow.update!(trigger_kind: "main_grader")
    write_config(<<~YAML)
      grade:
        - name: app-tests
          run: bin/rspec spec/models
          when_files_changed:
            - "app/**"
        - name: docs-tests
          run: bin/check-docs
          when_files_changed:
            - "docs/**"
    YAML
    record_target_health("//:grade/app-tests", status: "passed")
    record_target_health("//:grade/docs-tests", status: "passed")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      step: fanout,
      run: run,
      commit_sha: "abc123",
      grader_fingerprint: current_fingerprint,
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "passed",
      checked_at: 1.hour.ago
    )

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[app-tests docs-tests])
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY)).to eq([])
    expect(workflow.artifact(GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY)).to be_nil
  end

  it "does not reuse a subset-only success when the current changed files activate more graders" do
    write_config(<<~YAML)
      grade:
        - name: backend
          run: bin/rspec
          when_files_changed:
            - "app/**"
        - name: frontend
          run: npm test
          when_files_changed:
            - "web/**"
    YAML
    stub_changed_files("app/model.rb", "web/component.tsx")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      step: fanout,
      run: run,
      commit_sha: "abc123",
      grader_fingerprint: current_fingerprint,
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "passed",
      checked_at: 1.hour.ago,
      metadata: { "grader_names" => [ "backend" ] }
    )

    expect { handler.call }.to change { workflow.steps.where(kind: "grader").count }.by(2)
    expect(workflow.reload.artifact(GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY)).to be_nil
    expect(workflow.steps.where(kind: "grader").order(:position).pluck(:details).map { |details| details["name"] })
      .to eq(%w[backend frontend])
  end

  it "uses all-phase graders in CI failure contexts when no CI-specific grader is configured" do
    workflow.update!(trigger_kind: "ci_failure")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["command"]).to eq("bin/rspec")
    expect(details["phase"]).to eq("ci")
  end

  # Repos mid-upgrade may still declare `fast:`. It is parsed so the config
  # keeps loading, but it selects nothing.
  it "ignores a legacy fast command and uses run" do
    workflow.update!(trigger_kind: "auto_merge")
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          fast: COVERAGE=false bin/rspec
    YAML

    handler.call

    details = workflow.steps.find_by!(kind: "grader").details
    expect(details["command"]).to eq("bin/rspec")
    expect(details).not_to have_key("fast_command")
    expect(details).not_to have_key("fast_variant")
  end

  it "uses the same command on later grade-loop iterations" do
    step.update!(iteration: 2)
    collect.update!(iteration: 2)
    run.update!(iteration: 2)
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    expect(workflow.steps.find_by!(kind: "grader").details["command"]).to eq("bin/rspec")
  end

  it "materializes graders whose when_files_changed patterns match changed files" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("website/src/index.js", "app/models/user.rb")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[website-build rspec])
  end

  it "fails when the root grade config is invalid instead of passing through collect" do
    write_config("grade:\n  - name: tests\n    run: [\n")

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      /\.syrus\.yml grade config is invalid: YAML parse error/
    )
    expect(workflow.steps.where(kind: "grader")).to be_empty
  end

  it "materializes a nested CLI grader target for core CLI changes" do
    write_config("grade: []\n")
    FileUtils.mkdir_p(@ws_path.join("cli"))
    @ws_path.join("cli/.syrus.yml").write(<<~YAML)
      project:
        id: cli
        label: CLI
        kind: cli

      prepare:
        - GOWORK=off mise exec go@1.26.5 -- go mod download

      grade:
        - type: go-test
    YAML
    stub_changed_files("cli/cmd/jobs.go")

    handler.call

    grader_step = workflow.steps.find_by!(kind: "grader")
    expect(grader_step.details).to include(
      "name" => "cli-go-tests",
      "target_label" => "//cli:grade/go-tests",
      "command" => "mise exec go@1.26.5 -- sh -c 'cd cli && { go list ./... >/dev/null 2>&1 || export GOWORK=off; } && go test ./...'"
    )
    expect(grader_step.details["prepare_targets"]).to eq([
      { "target_label" => "//cli:prepare", "commands" => [ "GOWORK=off mise exec go@1.26.5 -- go mod download" ], "project_path" => "cli" }
    ])
    expect(workflow.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY)).to contain_exactly(
      include(
        "name" => "cli-go-tests",
        "target_label" => "//cli:grade/go-tests",
        "affected" => true
      )
    )
  end

  it "does not materialize a duplicate grader batch when fanout is retried after inserting steps" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
        - name: react-tests
          run: bin/test-react
    YAML

    handler.call
    first_batch_ids = workflow.steps.where(kind: "grader").order(:position).pluck(:id)

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.pluck(:id)).to eq(first_batch_ids)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[rspec react-tests])
  end

  it "skips graders whose when_files_changed patterns do not match any changed files" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[rspec])
  end

  it "runs a grader when an explicitly-declared dependency target changed" do
    write_config(<<~YAML)
      targets:
        - name: library
          kind: library
          sources: ["lib/**"]
      grade:
        - name: library-tests
          run: bin/rspec spec/lib
          when_files_changed:
            - "spec/lib/**"
          deps: [":library"]
    YAML
    stub_changed_files("lib/service.rb")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[library-tests])
    expect(grader_steps.first.details["target_label"]).to eq("//:grade/library-tests")
  end

  it "keeps skipping a dependency-aware grader when neither the grader nor dependency target changed" do
    write_config(<<~YAML)
      targets:
        - name: library
          kind: library
          sources: ["lib/**"]
      grade:
        - name: library-tests
          run: bin/rspec spec/lib
          when_files_changed:
            - "spec/lib/**"
          deps: [":library"]
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(0)
  end

  it "stores prepare dependency commands for the materialized grader" do
    write_config(<<~YAML)
      targets:
        - name: deps
          kind: prepare
          run: npm ci
        - name: library
          kind: library
          sources: ["lib/**"]
          deps: [":deps"]
      grade:
        - name: library-tests
          run: bin/rspec spec/lib
          when_files_changed:
            - "spec/lib/**"
          deps: [":library"]
    YAML
    stub_changed_files("lib/service.rb")

    handler.call

    grader_step = workflow.steps.find_by!(kind: "grader")
    expect(grader_step.details["prepare_commands"]).to eq([ "npm ci" ])
    expect(grader_step.details["prepare_targets"]).to eq([
      { "target_label" => "//:deps", "commands" => [ "npm ci" ] }
    ])
  end

  it "stores nested prepare dependency project paths for materialized graders" do
    FileUtils.mkdir_p(@ws_path.join("cli"))
    @ws_path.join("cli/.syrus.yml").write(<<~YAML)
      prepare:
        - npm ci
    YAML
    write_config(<<~YAML)
      grade:
        - name: cli-tests
          run: npm test
          deps: ["//cli:prepare"]
    YAML

    handler.call

    grader_step = workflow.steps.find_by!(kind: "grader")
    expect(grader_step.details["prepare_targets"]).to eq([
      { "target_label" => "//cli:prepare", "commands" => [ "npm ci" ], "project_path" => "cli" }
    ])
  end

  it "fails clearly when configured dependency labels are missing" do
    write_config(<<~YAML)
      grade:
        - name: library-tests
          run: bin/rspec spec/lib
          when_files_changed:
            - "spec/lib/**"
          deps: [":missing"]
    YAML
    stub_changed_files("lib/service.rb")

    expect { handler.call }.to raise_error(TargetGraph::ValidationError, /depends on unknown target \/\/:missing/)
  end

  it "names every skipped grader in a single summary line" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: docs-build
          run: make docs
          when_files_changed:
            - "docs/**"
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("skipped 2 unaffected target(s): docs-build, website-build")
  end

  # One log line per evaluated target is what made this step take minutes: a
  # monorepo skips most of a hundred-plus targets and every log call is a
  # synchronous insert into a job_logs table measured in millions of rows.
  # The per-target record lives in the selections artifact, which is the
  # queryable source; the log only needs to say which were skipped.
  it "writes one line for the skipped set rather than one per skipped grader" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: docs-build
          run: make docs
          when_files_changed:
            - "docs/**"
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    skip_lines = run.reload.job_logs.pluck(:chunk).select { |c| c.include?("skipped") && c.include?("unaffected") }
    expect(skip_lines.size).to eq(1)
  end

  it "still records every skipped target in the selections artifact" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    entries = workflow.reload.artifact(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY)
    expect(entries).to include(
      include("name" => "website-build", "affected" => false, "target_label" => "//:grade/website-build")
    )
  end

  it "logs each selected grader with its reason and target label" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("selected rspec (repo-wide (no source scope declared)) [//:grade/rspec]")
  end

  it "skips materializing a grader target when target health proves the same inputs already passed" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          metadata:
            ci_checks: [react]
    YAML
    health = record_target_health("//:grade/rspec", status: "passed")

    handler.call

    expect(workflow.steps.where(kind: "grader")).to be_empty
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY)).to include(
      include(
        "name" => "rspec",
        "target_label" => "//:grade/rspec",
        "ci_checks" => [ "react" ],
        "target_health_record_id" => health.id,
        "commit_sha" => "previous123"
      )
    )
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("skipped rspec (latest target health record passed from previou) [//:grade/rspec]")
  end

  # A repair that changed code normally stands target-health narrowing down,
  # so every required grader reruns -- 63 of them on a landing train, to
  # re-prove results from minutes earlier. The landing definitions trust the
  # per-grader answer instead: fingerprints recomputed from the post-repair
  # workspace, dependency closure included, so a grader the repair could not
  # have affected keeps its pass.
  it "narrows by target health after a code-changing repair for a landing definition" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    workflow.update!(trigger_kind: "merge_train")
    record_target_health("//:grade/rspec", status: "passed")
    code_changing_repair!

    handler.call

    expect(workflow.steps.where(kind: "grader")).to be_empty
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("skipped rspec")
  end

  def build_iteration_handler(iteration)
    collect_step = Step.create!(workflow: workflow, kind: "grader_collect", position: 100 + iteration * 100 + 2, iteration: iteration, loop_id: loop_id)
    fanout_step = Step.create!(workflow: workflow, kind: "grader_fanout", position: 100 + iteration * 100 + 1, iteration: iteration, loop_id: loop_id, next_step_id: collect_step.id)
    run = fanout_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: fanout_step.iteration)
    handler = described_class.new(run)
    fake_ws2 = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path, base_ref: "origin/main")
    allow(handler).to receive(:workspace).and_return(fake_ws2)
    handler
  end

  # Sorting whole grader rows with large details can exhaust MySQL sort memory.
  describe "looking up earlier passed graders" do
    before do
      write_config(<<~YAML)
        grade:
          - name: rspec
            run: bin/rspec
          - name: lint
            run: bin/rubocop
      YAML
      step.update!(iteration: 2)
      collect_step.update!(iteration: 2)
      run.update!(iteration: 2)
      handler.call
      workflow.steps.where(kind: "grader", iteration: 2).each do |grader|
        grader.update!(state: "succeeded", details: grader.details.merge("padding" => "x" * 10_000))
        next unless grader.details["name"] == "rspec"

        Step.create!(workflow: workflow, kind: "grader", state: "succeeded", position: 10,
                     iteration: 1, loop_id: loop_id, details: grader.details)
      end
    end

    def expect_latest_passes
      retry_handler = build_iteration_handler(3)
      sorted_rows = whole_row_sorted_statements("steps") { retry_handler.call }
        .select { |sql| sql.include?("loop_id") && sql.include?("state") && sql.match?(/ORDER BY .*iteration/i) }

      expect(sorted_rows).to be_empty
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(
        include("name" => "rspec", "source_iteration" => 2),
        include("name" => "lint", "source_iteration" => 2)
      )
    end

    it "reuses the newest pass per grader after a landing repair without sorting whole rows" do
      workflow.update!(trigger_kind: "merge_train")
      code_changing_repair!(iteration: 3)
      expect_latest_passes
    end

    it "reuses the newest pass per grader on an infrastructure retry without sorting whole rows" do
      collect_step.update!(details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true })
      expect_latest_passes
    end
  end

  describe "after an agentic rebase during landing" do
    let(:agentic_config) do
      <<~YAML
        grade:
          - name: docs-lint
            run: bin/lint-docs
            when_files_changed: ["docs/**"]
          - name: ruby-specs
            run: bin/rspec
            when_files_changed: ["app/**"]
          - name: repo-wide
            run: bin/smoke
      YAML
    end

    def prior_manifest_entry(name)
      graph = TargetGraph::Compiler.compile(@ws_path)
      fingerprints = TargetGraph::Fingerprints.for_target(workspace_path: @ws_path, graph: graph, label: TargetGraph::Label.parse("//:grade/#{name}"))
      {
        "name" => name,
        "target_label" => "//:grade/#{name}",
        "required" => true,
        "outcome" => GraderOutcome::PASSED,
        "source" => "ran",
        "command_fingerprint" => fingerprints.command_fingerprint,
        "environment_fingerprint" => fingerprints.environment_fingerprint,
        "has_evidence" => true
      }
    end

    # The landing validation the rebase would otherwise discard: green for the
    # pre-rebase head, recorded by the same fanout fingerprint.
    def arrange_agentic_rebase(touched_files:, trust: true, base_changed_files: [], trigger_kind: "merge_train")
      write_config(agentic_config)
      workflow.update!(trigger_kind: trigger_kind)
      job.repository.update!(trust_clean_rebase_grade: trust)
      stub_changed_files("app/a.rb", "docs/a.md")
      # What the base itself changed between the graded base and the one the
      # rebase landed on.
      allow(@git).to receive(:run).with("diff", "--name-only", "--no-renames", "oldbase", "base123", chdir: anything)
        .and_return(base_changed_files.join("\n"))
      LandingValidationCache.record!(
        workflow: workflow, head_sha: "pre123", base_sha: "oldbase", base_ref: "main",
        grader_fingerprint: current_fingerprint, validation_source: "graders"
      )
      workflow.set_artifact!(
        LandingValidationManifest::ARTIFACT_KEY,
        { "head_sha" => "pre123", "targets" => %w[docs-lint ruby-specs repo-wide].map { |name| prior_manifest_entry(name) } }
      )
      LandingAgenticRebase.record!(
        workflow: workflow, head_sha: "abc123", base_sha: "base123", base_ref: "main",
        pre_head_sha: "pre123", touched_files: touched_files
      )
    end

    def grader_names = workflow.steps.where(kind: "grader").map { |grader| grader.details["name"] }

    it "carries graders no touched file reaches and re-runs the ones that cover a touched file" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ])

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "repo-wide")
      carried = workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)
      expect(carried).to contain_exactly(
        include("name" => "ruby-specs", "target_label" => "//:grade/ruby-specs", "reason" => a_string_including("none inside"))
      )
      decisions = workflow.artifact(LandingAgenticRebase::DECISIONS_ARTIFACT_KEY)
      expect(decisions["touched_files"]).to eq([ "docs/a.md" ])
      expect(decisions["rerun"].map { |entry| entry["name"] }).to contain_exactly("docs-lint", "repo-wide")
    end

    it "re-runs a repo-wide grader when a touched file falls under no narrower scope" do
      arrange_agentic_rebase(touched_files: [ "README.md" ])

      handler.call

      expect(grader_names).to eq([ "repo-wide" ])
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY).map { |entry| entry["name"] }).to contain_exactly("docs-lint", "ruby-specs")
    end

    # The prior grade ran on the old base. A file the base changed since then
    # reaches the rebased tree as surely as one the agent touched.
    it "re-runs a grader whose scope a file the base itself changed reaches" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ], base_changed_files: [ "app/b.rb" ], trigger_kind: "auto_merge")

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "ruby-specs", "repo-wide")
    end

    it "carries a grader the base's own changes do not reach" do
      arrange_agentic_rebase(touched_files: [ "app/a.rb" ], base_changed_files: [ "app/b.rb" ], trigger_kind: "auto_merge")

      handler.call

      expect(grader_names).to contain_exactly("ruby-specs", "repo-wide")
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY).map { |entry| entry["name"] }).to eq([ "docs-lint" ])
    end

    # A merge train lands only a tree it graded: with the base moved under
    # it, nothing from the old base's grade is carried.
    it "re-validates a merge train in full when the base moved under it" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ], base_changed_files: [ "README.md" ])

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "ruby-specs", "repo-wide")
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to eq([])
    end

    it "re-validates in full when what the base changed cannot be listed" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ], trigger_kind: "auto_merge")
      allow(@git).to receive(:run).with("diff", "--name-only", "--no-renames", "oldbase", "base123", chdir: anything)
        .and_raise(GitRunner::GitError.new(%w[git diff], 128, "bad object oldbase"))

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "ruby-specs", "repo-wide")
    end

    it "re-validates in full when the repository does not trust clean rebases" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ], trust: false)

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "ruby-specs", "repo-wide")
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to eq([])
    end

    it "re-validates in full when the record is for a different head" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ])
      workflow.set_artifact!(LandingAgenticRebase::ARTIFACT_KEY, workflow.artifact(LandingAgenticRebase::ARTIFACT_KEY).merge("head_sha" => "other"))

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "ruby-specs", "repo-wide")
    end

    it "re-validates in full when the prior validation was for a different head than the rebase started from" do
      arrange_agentic_rebase(touched_files: [ "docs/a.md" ])
      workflow.set_artifact!(LandingValidationManifest::ARTIFACT_KEY, workflow.artifact(LandingValidationManifest::ARTIFACT_KEY).merge("head_sha" => "stale"))

      handler.call

      expect(grader_names).to contain_exactly("docs-lint", "ruby-specs", "repo-wide")
    end
  end

  it "reruns everything after a code-changing repair for an ordinary workflow" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    record_target_health("//:grade/rspec", status: "passed")
    code_changing_repair!

    handler.call

    expect(workflow.steps.where(kind: "grader").pluck(:state)).to eq([ "queued" ])
  end

  it "serializes reusable target health refs after executable dependencies without mixing hash and record shapes" do
    write_config(<<~YAML)
      targets:
        - name: deps
          kind: prepare
          run: npm ci
      grade:
        - name: rspec
          run: bin/rspec
          deps: [":deps"]
    YAML
    grader_health = record_target_health("//:grade/rspec", status: "passed")
    dependency_health = record_target_health("//:deps", status: "passed")

    handler.call

    expect(workflow.steps.where(kind: "grader")).to be_empty
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY)).to contain_exactly(
      include(
        "name" => "rspec",
        "target_health_record_refs" => contain_exactly(
          include("target_health_record_id" => grader_health.id),
          include("target_health_record_id" => dependency_health.id)
        )
      )
    )
  end

  it "does not skip optional grader targets from reusable target health" do
    write_config(<<~YAML)
      grade:
        - name: lint
          run: bin/rubocop
          required: false
    YAML
    record_target_health("//:grade/lint", status: "passed")

    handler.call

    grader_steps = workflow.steps.where(kind: "grader")
    expect(grader_steps.map { |s| s.details["name"] }).to eq([ "lint" ])
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY)).to eq([])
  end

  it "materializes a required grader when the matching target health fingerprint is stale" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    record_target_health("//:grade/rspec", status: "passed", overrides: { input_fingerprint: "stale-input" })

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("target health miss for rspec: target health is unknown [//:grade/rspec]")
  end

  it "materializes a grader when an executable dependency target is stale" do
    write_config(<<~YAML)
      targets:
        - name: deps
          kind: prepare
          run: npm ci
      grade:
        - name: rspec
          run: bin/rspec
          deps: [":deps"]
    YAML
    record_target_health("//:grade/rspec", status: "passed")
    record_target_health("//:deps", status: "passed", overrides: { input_fingerprint: "stale-dependency-input" })

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("target health miss for rspec: dependency //:deps target health is unknown [//:grade/rspec]")
  end

  it "materializes a grader when the latest matching target health record failed" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    record_target_health("//:grade/rspec", status: "passed", checked_at: 2.hours.ago, overrides: { commit_sha: "oldpass" })
    record_target_health("//:grade/rspec", status: "failed", checked_at: 1.hour.ago, overrides: { commit_sha: "newfail" })

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("target health miss for rspec: latest target health is failed [//:grade/rspec]")
  end

  it "materializes a grader when no matching target health record exists" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
    expect(workflow.reload.artifact(Steps::GraderFanout::TARGET_HEALTH_FORCED_ARTIFACT_KEY)).to include(
      include(
        "name" => "rspec",
        "target_label" => "//:grade/rspec",
        "reason" => "target health is unknown",
        "target_fingerprints" => include(
          "input_fingerprint" => match(/\A[0-9a-f]{64}\z/),
          "command_fingerprint" => match(/\A[0-9a-f]{64}\z/),
          "environment_fingerprint" => match(/\A[0-9a-f]{64}\z/)
        )
      )
    )
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("target health miss for rspec: target health is unknown [//:grade/rspec]")
    expect(chunks).to include("forced validation for rspec (target health is unknown) [//:grade/rspec]")

    # Regression: copying full per-target fingerprints into the Step row made a
    # large repository's fan-out Step exceed MySQL's sort buffer, and every
    # query sorting full step rows failed. The artifact keeps them; the Step's
    # summary copy does not.
    details = run.step.reload.details
    [ Steps::GraderFanout::TARGET_HEALTH_FORCED_ARTIFACT_KEY, Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY ].each do |key|
      expect(details[key]).to include(include("name" => "rspec", "target_label" => "//:grade/rspec"))
      expect(details[key]).to all(satisfy { |entry| !entry.key?("target_fingerprints") })
    end
  end

  it "explains a dependency-triggered selection by the dependency's target label" do
    write_config(<<~YAML)
      targets:
        - name: library
          kind: library
          sources: ["lib/**"]
      grade:
        - name: library-tests
          run: bin/rspec spec/lib
          when_files_changed:
            - "spec/lib/**"
          deps: [":library"]
    YAML
    stub_changed_files("lib/service.rb")

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("selected library-tests (dependency //:library source scope matched a changed file) [//:grade/library-tests]")
  end

  it "stores when_files_changed in the materialized Step details" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
            - "docs/**"
    YAML
    stub_changed_files("website/src/index.js")

    handler.call

    grader_step = workflow.steps.find_by(kind: "grader")
    expect(grader_step.details["when_files_changed"]).to eq(%w[website/** docs/**])
  end

  it "stores junit_output in the materialized Step details when configured" do
    write_config(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          junit_output: tmp/rspec-results.xml
    YAML

    handler.call

    grader_step = workflow.steps.find_by(kind: "grader")
    expect(grader_step.details["junit_output"]).to eq("tmp/rspec-results.xml")
  end

  it "stores nil for junit_output in the materialized Step details when not configured" do
    write_grade_config("bin/rspec")

    handler.call

    grader_step = workflow.steps.find_by(kind: "grader")
    expect(grader_step.details["junit_output"]).to be_nil
  end

  it "stores explicit failures policy in the materialized Step details" do
    write_config(<<~YAML)
      grade:
        failures: allow_inherited
        steps:
          - name: tests
            run: bin/rspec
    YAML

    handler.call

    grader_step = workflow.steps.find_by(kind: "grader")
    expect(grader_step.details["failures"]).to eq("allow_inherited")
  end

  it "stores base retry strategy in the materialized Step details" do
    write_config(<<~YAML)
      grade:
        steps:
          - name: tests
            run: bin/rspec
            base_retry:
              strategy: files_as_args
    YAML

    handler.call

    grader_step = workflow.steps.find_by(kind: "grader")
    expect(grader_step.details["base_retry"]).to eq("strategy" => "files_as_args", "command" => nil)
  end

  it "stores strict failures policy by default" do
    write_config(<<~YAML)
      grade:
        - name: react-tests
          run: bin/test-react
          junit_output: .syrus/grade-output/react-tests-junit.xml
    YAML

    handler.call

    grader_step = workflow.steps.find_by(kind: "grader")
    expect(grader_step.details["failures"]).to eq("strict")
  end

  it "passes through when all graders have no when_files_changed and changed_files is empty" do
    write_config(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
    YAML
    stub_changed_files  # no changed files

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(1)
  end

  it "runs every grader and does not cache a changed-files fingerprint when the git diff command fails" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: rspec
          run: bin/rspec
    YAML
    allow(@git).to receive(:run).with("diff", "--name-only", anything, chdir: anything)
      .and_raise(GitRunner::GitError.new([], -1, "no commits yet"))

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[website-build rspec])
    expect(step.reload.details["grader_fanout_outcome"]).to eq("materialized")
    expect(workflow.reload.artifact("grade_plan_changed_files")).to be_nil
    expect(workflow.artifact("grade_plan_changed_files_fingerprint")).to be_nil
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("could not determine changed files")
    expect(chunks).to include("selected website-build (changed files unavailable)")
  end

  it "runs every grader and does not cache a changed-files fingerprint when a landing validation has no predicted base" do
    workflow.update!(trigger_kind: "landing_validation")
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
        - name: rspec
          run: bin/rspec
    YAML

    handler.call

    grader_steps = workflow.steps.where(kind: "grader").order(:position)
    expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[website-build rspec])
    expect(step.reload.details["grader_fanout_outcome"]).to eq("materialized")
    expect(workflow.reload.artifact("grade_plan_changed_files")).to be_nil
    expect(workflow.artifact("grade_plan_changed_files_fingerprint")).to be_nil
    expect(@git).not_to have_received(:run).with("diff", "--name-only", anything, chdir: anything)
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("could not determine changed files: base ref is unavailable")
    expect(chunks).to include("selected website-build (changed files unavailable)")
  end

  it "skips through without materializing any steps when all graders are skipped" do
    write_config(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
    YAML
    stub_changed_files("app/models/user.rb")

    handler.call

    expect(workflow.steps.where(kind: "grader").count).to eq(0)
    expect(step.reload.details["grader_fanout_outcome"]).to eq("all_graders_skipped")
    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("all graders skipped")
  end

  # --- Ecosystem affected_tests ---------------------------------

  describe "Ecosystem affected_tests" do
    after { Syrus::PluginRegistry.reset! }

    def register_analyzer(&block)
      analyzer = Class.new do
        define_singleton_method(:affected_tests) do |context|
          block.call(repo_path: context.workspace_path, changed_files: context.changed_files)
        end
      end
      register_ecosystem_provider(name: "affected-tests-#{analyzer.object_id}", provider: analyzer,
        provisional: %i[affected_tests])
      analyzer
    end

    it "is unaffected when no analyzer is registered (regression-safe default)" do
      write_config(<<~YAML)
        grade:
          - name: website-build
            run: npm --prefix website run build
            when_files_changed:
              - "website/**"
          - name: rspec
            run: bin/rspec
      YAML
      stub_changed_files("app/models/user.rb")

      handler.call

      grader_steps = workflow.steps.where(kind: "grader").order(:position)
      expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[rspec])
    end

    it "runs a grader an analyzer reports as transitively affected, which glob-only matching would have skipped" do
      write_config(<<~YAML)
        grade:
          - name: website-build
            run: npm --prefix website run build
            when_files_changed:
              - "website/**"
          - name: rspec
            run: bin/rspec
      YAML
      stub_changed_files("app/models/user.rb")
      register_analyzer { |repo_path:, changed_files:| [ "website/src/generated_from_user.js" ] }

      handler.call

      grader_steps = workflow.steps.where(kind: "grader").order(:position)
      expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[website-build rspec])
    end

    it "does not affect graders whose when_files_changed already matches the raw diff" do
      write_config(<<~YAML)
        grade:
          - name: rspec
            run: bin/rspec
            when_files_changed:
              - "app/**"
      YAML
      stub_changed_files("app/models/user.rb")
      register_analyzer { |repo_path:, changed_files:| [] }

      handler.call

      expect(workflow.steps.where(kind: "grader").count).to eq(1)
    end

    it "falls back to glob-only behavior when the analyzer declines by returning nil" do
      write_config(<<~YAML)
        grade:
          - name: website-build
            run: npm --prefix website run build
            when_files_changed:
              - "website/**"
          - name: rspec
            run: bin/rspec
      YAML
      stub_changed_files("app/models/user.rb")
      register_analyzer { |repo_path:, changed_files:| nil }

      handler.call

      grader_steps = workflow.steps.where(kind: "grader").order(:position)
      expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[rspec])
    end

    it "falls back to glob-only behavior rather than silently skipping a grader when the analyzer raises" do
      write_config(<<~YAML)
        grade:
          - name: website-build
            run: npm --prefix website run build
            when_files_changed:
              - "website/**"
          - name: rspec
            run: bin/rspec
      YAML
      stub_changed_files("website/src/index.js")
      register_analyzer { |repo_path:, changed_files:| raise "boom" }

      handler.call

      grader_steps = workflow.steps.where(kind: "grader").order(:position)
      expect(grader_steps.map { |s| s.details["name"] }).to eq(%w[website-build rspec])
    end

    it "does not use analyzer-expanded files for the recorded changed-files fingerprint" do
      write_grade_config("bin/rspec")
      stub_changed_files("app/models/user.rb")
      register_analyzer { |repo_path:, changed_files:| [ "spec/models/user_spec.rb" ] }

      handler.call

      expect(workflow.reload.artifact("grade_plan_changed_files")).to eq([ "app/models/user.rb" ])
    end
  end

  it "persists the HEAD SHA to the workflow artifact" do
    write_grade_config("bin/rspec")

    handler.call

    expect(workflow.reload.artifact(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY)).to eq("abc123")
  end

  # --- grader-conclusion cache -------------------------------------------

  it "skips materializing graders after a successful conclusion for the same commit and plan" do
    write_grade_config("bin/rspec")
    cached = GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      step: fanout,
      run: run,
      commit_sha: "abc123",
      grader_fingerprint: current_fingerprint,
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "passed",
      checked_at: 1.hour.ago,
      metadata: { "grader_names" => [ "tests" ] }
    )

    expect { handler.call }.not_to change { workflow.steps.where(kind: "grader").count }
    expect(workflow.reload.artifact(GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY)).to include(
      "commit_sha" => "abc123",
      "grader_fingerprint" => current_fingerprint,
      "conclusion_id" => cached.id
    )
    expect(fanout.reload.next_step).to eq(collect)
  end

  it "does not reuse failed conclusions for the same commit and plan" do
    write_grade_config("bin/rspec")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      step: fanout,
      run: run,
      commit_sha: "abc123",
      grader_fingerprint: current_fingerprint,
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "failed",
      checked_at: 1.hour.ago
    )

    expect { handler.call }.to change { workflow.steps.where(kind: "grader").count }.by(1)
    expect(workflow.reload.artifact(GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY)).to be_nil
    expect(fanout.reload.next_step.kind).to eq("grader")
  end

  it "does not reuse successful conclusions when the grade plan changes" do
    write_grade_config("bin/rspec")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      step: fanout,
      run: run,
      commit_sha: "abc123",
      grader_fingerprint: current_fingerprint,
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "passed",
      checked_at: 1.hour.ago
    )
    write_grade_config("bin/rspec spec/models")

    expect { handler.call }.to change { workflow.steps.where(kind: "grader").count }.by(1)
    expect(workflow.reload.artifact(GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY)).to be_nil
  end

  # --- grade.rerun_only_failed ---------------------------------------------

  describe "grade.max_iterations" do
    it "persists a configured max_iterations onto the enclosing retry_until node" do
      workflow.update!(chain_template: [
        { "type" => "retry_until", "max_iterations" => 3, "repair" => [ "implement" ], "check" => %w[grader_fanout grader_collect] }
      ])
      write_config(<<~YAML)
        grade:
          max_iterations: 7
          steps:
            - name: tests
              run: bin/rspec
      YAML

      handler.call

      loop_node = workflow.reload.chain_template.find { |node| node["type"] == "retry_until" }
      expect(loop_node["max_iterations"]).to eq(7)
    end

    it "leaves chain_template untouched when no enclosing loop/retry_until node matches this step" do
      workflow.update!(chain_template: [
        { "type" => "retry_until", "max_iterations" => 3, "repair" => [ "implement" ], "check" => %w[some_other_check] }
      ])
      write_config(<<~YAML)
        grade:
          max_iterations: 7
          steps:
            - name: tests
              run: bin/rspec
      YAML

      original_chain = workflow.chain_template.deep_dup
      handler.call

      expect(workflow.reload.chain_template).to eq(original_chain)

      loop_node = workflow.reload.chain_template.find { |node| node["type"] == "retry_until" }
      expect(loop_node["max_iterations"]).to eq(3)
    end
  end

  describe "grade.rerun_only_failed" do
    def create_prior_grader_step(name:, state:, iteration: 1, details: {})
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 50,
        iteration: iteration,
        loop_id: loop_id,
        state: state,
        details: { "name" => name, "required" => true }.merge(details)
      )
    end

    def build_iteration_two_handler
      build_iteration_handler(2)
    end

    it "runs every active grader on the first iteration even when the flag is on" do
      write_config(<<~YAML)
        grade:
          rerun_only_failed: true
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML

      handler.call

      expect(workflow.steps.where(kind: "grader").map { |s| s.details["name"] }).to match_array(%w[tests lint])
    end

    it "reruns every active grader on later iterations when the flag is off (default)" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML
      create_prior_grader_step(name: "tests", state: "failed")
      create_prior_grader_step(name: "lint", state: "succeeded")

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to match_array(%w[tests lint])
    end

    it "reruns only inconclusive graders after an infrastructure-only iteration" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
              metadata:
                ci_checks: [react]
      YAML

      handler.call
      prior_graders = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      tests = prior_graders.fetch("tests")
      lint = prior_graders.fetch("lint")
      tests.update_columns(state: "failed")
      lint.update_columns(state: "succeeded")
      collect_step.update_columns(
        state: "failed",
        details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true }
      )

      # Regression: the prior collect was looked up as a whole row under the
      # steps association's ORDER BY. steps.details holds grader output, and
      # MySQL failed the fanout with "Out of sort memory".
      collect_lookups = whole_row_sorted_statements("steps") { build_iteration_two_handler.call }
        .select { |sql| sql.include?("loop_id") && sql.include?("iteration") && sql.match?(/\blimit\b/i) }

      expect(collect_lookups).to be_empty
      expect(workflow.steps.where(kind: "grader", iteration: 2).pluck(:details)).to contain_exactly(
        include("name" => "tests")
      )
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(
        include("name" => "lint", "ci_checks" => [ "react" ], "reason" => "passed before infrastructure-only retry")
      )
    end

    it "carries forward a grader that passed two iterations ago and was skipped during the intervening infrastructure retry" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML

      handler.call
      prior_graders = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      prior_graders.fetch("tests").update_columns(state: "failed")
      prior_graders.fetch("lint").update_columns(state: "succeeded")
      collect_step.update_columns(
        state: "failed",
        details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true }
      )

      build_iteration_two_handler.call
      workflow.steps.where(kind: "grader", iteration: 2).sole.update_columns(state: "failed")
      workflow.steps.find_by!(kind: "grader_collect", iteration: 2, loop_id: loop_id).update_columns(
        state: "failed",
        details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true }
      )

      build_iteration_handler(3).call

      expect(workflow.steps.where(kind: "grader", iteration: 3).pluck(:details)).to contain_exactly(
        include("name" => "tests")
      )
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(
        include("name" => "lint", "reason" => "passed before infrastructure-only retry", "source_iteration" => 1)
      )
    end

    it "reruns only failed graders after a repair iteration that produced no code change" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML

      handler.call
      prior_graders = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      prior_graders.fetch("tests").update_columns(state: "failed")
      prior_graders.fetch("lint").update_columns(state: "succeeded")
      repair_step = Step.create!(
        workflow: workflow,
        kind: "landing_fix",
        position: 150,
        iteration: 2,
        loop_id: loop_id
      )
      repair_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", iteration: 2)

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).pluck(:details)).to contain_exactly(
        include("name" => "tests")
      )
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(
        include("name" => "lint", "reason" => "passed before no-change repair retry")
      )
    end

    it "reruns only failed graders after a confirmed-not-broken repair records the unchanged head" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML

      handler.call
      prior_graders = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      prior_graders.fetch("tests").update_columns(state: "failed")
      prior_graders.fetch("lint").update_columns(state: "succeeded")
      repair_step = Step.create!(
        workflow: workflow,
        kind: "landing_fix",
        position: 150,
        iteration: 2,
        loop_id: loop_id
      )
      repair_step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        base_sha: "unchanged123",
        head_sha: "unchanged123",
        step_agent_diff: ""
      )

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).pluck(:details)).to contain_exactly(
        include("name" => "tests")
      )
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(
        include("name" => "lint", "reason" => "passed before no-change repair retry")
      )
    end

    it "reruns every active grader when the repair Run for this iteration committed a real diff" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML

      handler.call
      prior_graders = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      prior_graders.fetch("tests").update_columns(state: "failed")
      prior_graders.fetch("lint").update_columns(state: "succeeded")
      repair_step = Step.create!(
        workflow: workflow,
        kind: "landing_fix",
        position: 150,
        iteration: 2,
        loop_id: loop_id
      )
      repair_step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        head_sha: "fixed123",
        step_agent_diff: "diff --git a/app.rb b/app.rb\n+fix"
      )

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to match_array(%w[tests lint])
    end

    # Regression: a landing fix that touched app code re-ran every passed
    # rspec CI shard -- about an hour per repair round -- to re-prove tests the
    # fix never touched. The focused counterpart re-checks the repair instead.
    def repair_round_with_suite(diff_paths)
      workflow.update!(trigger_kind: "merge_train")
      write_config(<<~YAML)
        grade:
          steps:
            - name: failing
              run: bin/failing
            - name: suite-ci
              run: bin/suite-ci
              when_files_changed: ["app/**"]
              metadata:
                grader_type: rspec
                grader_mode: ci
            - name: suite-focused
              run: bin/suite-focused
              phases: [review]
              metadata:
                grader_type: rspec
                grader_mode: focused
      YAML
      stub_changed_files("app/models/job.rb")
      handler.call
      first = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      first.each_value { |grader| grader.update_columns(state: "succeeded") }
      first.fetch("failing").update_columns(state: "failed")
      repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 250, iteration: 2, loop_id: loop_id)
      repair.runs.create!(
        job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", iteration: 2,
        step_agent_diff: diff_paths.map { |path| "diff --git a/#{path} b/#{path}\n--- a/#{path}\n+++ b/#{path}\n@@ -1 +1 @@\n-old\n+new\n" }.join
      )
      build_iteration_two_handler.call
      workflow.steps.where(kind: "grader", iteration: 2).map { |grader| grader.details["name"] }
    end

    it "re-checks a repair with the focused grader instead of re-running a passed CI suite" do
      second = repair_round_with_suite(%w[app/models/job.rb])

      expect(second).to match_array(%w[failing suite-focused])
      carried = workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)
      expect(carried.map { |entry| entry["name"] }).to include("suite-ci")
    end

    it "re-runs the whole passed CI suite when the repair touches a suite-wide input" do
      second = repair_round_with_suite(%w[app/models/job.rb Gemfile.lock])

      expect(second).to match_array(%w[failing suite-ci])
    end

    it "narrows repeated landing repairs to failed, inconclusive, and repair-affected targets" do
      workflow.update!(trigger_kind: "merge_train")
      scoped = [
        [ "models", "app/models/**" ],
        [ "services", "app/services/**" ],
        [ "fixtures", "spec/fixtures/**" ]
      ]
      repo_wide = 126.times.map { |index| "repo-wide-#{index}" }
      steps_yaml = [
        "    - name: failed",
        "      run: bin/failed",
        "    - name: inconclusive",
        "      run: bin/inconclusive"
      ]
      scoped.each do |name, glob|
        steps_yaml.concat([
          "    - name: #{name}",
          "      run: bin/#{name}",
          "      when_files_changed: [\"#{glob}\"]"
        ])
      end
      repo_wide.each do |name|
        steps_yaml.concat([ "    - name: #{name}", "      run: bin/#{name}" ])
      end
      write_config("grade:\n  steps:\n#{steps_yaml.join("\n")}\n")
      stub_changed_files("app/models/job.rb", "app/services/runner.rb", "spec/fixtures/jobs.yml")

      handler.call

      first_graders = workflow.steps.where(kind: "grader", iteration: 1).index_by { |grader| grader.details["name"] }
      configured_names = %w[failed inconclusive] + scoped.map(&:first) + repo_wide
      expect(first_graders.keys).to match_array(configured_names)
      first_graders.each_value { |grader| grader.update_columns(state: "succeeded") }
      first_graders.fetch("failed").update_columns(state: "failed")
      first_graders.fetch("inconclusive").update_columns(state: "cancelled")

      repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 250, iteration: 2, loop_id: loop_id)
      repair.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        step_agent_diff: %w[
          app/models/job.rb
          app/services/runner.rb
          app/models/user.rb
          app/services/router.rb
          app/models/step.rb
          app/services/collector.rb
        ].map { |path| "diff --git a/#{path} b/#{path}\n--- a/#{path}\n+++ b/#{path}\n@@ -1 +1 @@\n-old\n+new\n" }.join
      )

      build_iteration_two_handler.call

      second_names = workflow.steps.where(kind: "grader", iteration: 2).map { |grader| grader.details["name"] }
      expect(second_names).to match_array(%w[failed inconclusive models services])
      second_carried = workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)
      expect(second_carried.pluck("name")).to match_array(configured_names - second_names)
      explanations = workflow.artifact(described_class::SELECTION_EXPLANATIONS_ARTIFACT_KEY).index_by { |entry| entry["name"] }
      expect(explanations.fetch("failed")).to include("explanation" => "prior_failure", "selected" => true)
      expect(explanations.fetch("models")).to include("explanation" => "repair_affected", "selected" => true)
      expect(explanations.fetch("repo-wide-0")).to include("explanation" => "carried_forward", "selected" => false)

      workflow.steps.where(kind: "grader", iteration: 2).each { |grader| grader.update_columns(state: "succeeded") }
      workflow.steps.where(kind: "grader", iteration: 2).find { |grader| grader.details["name"] == "inconclusive" }.update_columns(state: "failed")
      fixture_repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 350, iteration: 3, loop_id: loop_id)
      fixture_repair.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 3,
        step_agent_diff: "diff --git a/spec/fixtures/jobs.yml b/spec/fixtures/jobs.yml\n--- a/spec/fixtures/jobs.yml\n+++ b/spec/fixtures/jobs.yml\n@@ -1 +1 @@\n-old\n+new\n"
      )

      build_iteration_handler(3).call

      third_names = workflow.steps.where(kind: "grader", iteration: 3).map { |grader| grader.details["name"] }
      expect(third_names).to match_array(%w[inconclusive fixtures])
      third_carried = workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)
      expect(third_carried.pluck("name")).to match_array(configured_names - third_names)
    end

    it "reruns a prior failed grader after the repair removes its last matching file from the cumulative diff" do
      workflow.update!(trigger_kind: "merge_train")
      write_config(<<~YAML)
        grade:
          steps:
            - name: models
              run: bin/models
              when_files_changed: ["app/models/**"]
            - name: services
              run: bin/services
              when_files_changed: ["app/services/**"]
      YAML
      stub_changed_files("app/models/job.rb")

      handler.call
      workflow.steps.where(kind: "grader", iteration: 1).sole.update_columns(state: "failed")

      repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 250, iteration: 2, loop_id: loop_id)
      repair.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        step_agent_diff: "diff --git a/app/models/job.rb b/app/models/job.rb\n--- a/app/models/job.rb\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n"
      )
      stub_changed_files

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |grader| grader.details["name"] }).to eq([ "models" ])
      expect(workflow.reload.artifact(described_class::SELECTION_EXPLANATIONS_ARTIFACT_KEY)).to include(
        include("name" => "models", "explanation" => "prior_failure", "selected" => true)
      )
    end

    it "deduplicates equivalent failed CI variants with the same identities and inputs" do
      workflow.update!(trigger_kind: "merge_train")
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
              phases: [landing]
            - name: tests-ci
              run: bin/rspec
              phases: [landing]
      YAML

      handler.call
      workflow.steps.where(kind: "grader", iteration: 1).each do |grader|
        grader.update_columns(state: "failed")
        grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed", iteration: 1)
      end
      allow(TestEvidenceLookup).to receive(:failed_test_cases_for).and_return([
        { "identity" => "spec/models/job_spec.rb\0fails", "file_path" => "spec/models/job_spec.rb" }
      ])
      repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 250, iteration: 2, loop_id: loop_id)
      repair.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        step_agent_diff: "diff --git a/app/models/job.rb b/app/models/job.rb\n--- a/app/models/job.rb\n+++ b/app/models/job.rb\n@@ -1 +1 @@\n-old\n+new\n"
      )

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |grader| grader.details["name"] }).to eq([ "tests" ])
      expect(workflow.reload.artifact(described_class::DEDUPLICATED_ARTIFACT_KEY)).to contain_exactly(
        include("name" => "tests-ci", "canonical_name" => "tests")
      )
      expect(workflow.artifact(described_class::SELECTION_EXPLANATIONS_ARTIFACT_KEY)).to include(
        include("name" => "tests-ci", "explanation" => "deduplicated", "selected" => false)
      )
    end

    it "reruns repo-wide graders for changed fingerprints or an explicit always-rerun policy" do
      workflow.update!(trigger_kind: "merge_train")
      write_config(<<~YAML)
        grade:
          steps:
            - name: configured
              run: bin/check-v1
            - name: volatile
              run: bin/volatile
              metadata:
                always_rerun: true
      YAML
      handler.call
      workflow.steps.where(kind: "grader", iteration: 1).each { |grader| grader.update_columns(state: "succeeded") }

      write_config(<<~YAML)
        grade:
          steps:
            - name: configured
              run: bin/check-v2
            - name: volatile
              run: bin/volatile
              metadata:
                always_rerun: true
      YAML
      repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 250, iteration: 2, loop_id: loop_id)
      repair.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        step_agent_diff: "diff --git a/app/models/job.rb b/app/models/job.rb\n--- a/app/models/job.rb\n+++ b/app/models/job.rb\n@@ -1 +1 @@\n-old\n+new\n"
      )

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |grader| grader.details["name"] }).to match_array(%w[configured volatile])
      explanations = workflow.reload.artifact(described_class::SELECTION_EXPLANATIONS_ARTIFACT_KEY).index_by { |entry| entry["name"] }
      expect(explanations.fetch("configured")["explanation"]).to eq("fingerprint_changed")
      expect(explanations.fetch("volatile")["explanation"]).to eq("explicitly_always_run")
    end

    # Regression (formal/SyrusModel/RepairReuse.lean): the repair's own diff
    # is not everything that changed in its iteration -- format and generate
    # commit after it. A repo-wide grader whose dependency's sources changed
    # that way kept its earlier pass, because only command and environment
    # fingerprints were compared for it.
    it "reruns a repo-wide grader when its dependency's sources changed outside the repair's own diff" do
      workflow.update!(trigger_kind: "merge_train")
      write_config(<<~YAML)
        targets:
          - name: library
            kind: library
            sources: ["lib/**"]
        grade:
          steps:
            - name: suite
              run: bin/suite
              deps: [":library"]
            - name: lint
              run: bin/lint
      YAML
      FileUtils.mkdir_p(@ws_path.join("lib"))
      File.write(@ws_path.join("lib/generated.rb"), "VERSION = 1\n")
      allow(@git).to receive(:run).with("ls-files", chdir: anything).and_return("lib/generated.rb\n")
      handler.call
      workflow.steps.where(kind: "grader", iteration: 1).each { |grader| grader.update_columns(state: "succeeded") }

      # The repair touched an unrelated file; a later generate step rewrote
      # the dependency's source.
      File.write(@ws_path.join("lib/generated.rb"), "VERSION = 2\n")
      repair = Step.create!(workflow: workflow, kind: "landing_fix", position: 250, iteration: 2, loop_id: loop_id)
      repair.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        step_agent_diff: "diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-old\n+new\n"
      )

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |grader| grader.details["name"] }).to eq([ "suite" ])
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(include("name" => "lint"))
    end

    it "does not carry a pass across a repair iteration that committed a real diff" do
      write_config(<<~YAML)
        grade:
          rerun_only_failed: true
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML
      create_prior_grader_step(name: "tests", state: "failed")
      create_prior_grader_step(name: "lint", state: "succeeded")
      record_target_health("//:grade/lint", status: "passed")
      repair_step = Step.create!(
        workflow: workflow,
        kind: "landing_fix",
        position: 150,
        iteration: 2,
        loop_id: loop_id
      )
      repair_step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        head_sha: "fixed123",
        step_agent_diff: "diff --git a/app.rb b/app.rb\n+fix"
      )

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to match_array(%w[tests lint])
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to eq([])
    end

    it "reuses graders from the repair iteration on the following transient-only retry" do
      write_config(<<~YAML)
        grade:
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML
      repair_step = Step.create!(
        workflow: workflow,
        kind: "landing_fix",
        position: 150,
        iteration: 2,
        loop_id: loop_id
      )
      repair_step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        iteration: 2,
        base_sha: "before123",
        head_sha: "fixed123",
        step_agent_diff: "diff --git a/app.rb b/app.rb\n+fix"
      )

      build_iteration_two_handler.call
      repaired_graders = workflow.steps.where(kind: "grader", iteration: 2).index_by { |grader| grader.details["name"] }
      repaired_graders.fetch("tests").update_columns(state: "failed")
      repaired_graders.fetch("lint").update_columns(state: "succeeded")
      workflow.steps.find_by!(kind: "grader_collect", iteration: 2, loop_id: loop_id).update_columns(
        state: "failed",
        details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true }
      )

      build_iteration_handler(3).call

      expect(workflow.steps.where(kind: "grader", iteration: 3).pluck(:details)).to contain_exactly(
        include("name" => "tests")
      )
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to contain_exactly(
        include(
          "name" => "lint",
          "reason" => "passed before infrastructure-only retry",
          "source_iteration" => 2
        )
      )
    end

    it "carries forward a previously passing required grader only when target health still proves the current fingerprints" do
      write_config(<<~YAML)
        grade:
          rerun_only_failed: true
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML
      create_prior_grader_step(name: "tests", state: "failed")
      create_prior_grader_step(name: "lint", state: "succeeded")
      health = record_target_health("//:grade/lint", status: "passed")

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to eq([ "tests" ])
      carried_forward = workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)
      expect(carried_forward).to contain_exactly(
        include(
          "name" => "lint",
          "required" => true,
          "target_label" => "//:grade/lint",
          "target_health_record_refs" => [ include("target_health_record_id" => health.id) ]
        )
      )
    end

    it "reruns a previously passing grader when a retry repair made its target health stale" do
      write_config(<<~YAML)
        grade:
          rerun_only_failed: true
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
      YAML
      create_prior_grader_step(name: "tests", state: "failed")
      create_prior_grader_step(name: "lint", state: "succeeded")
      record_target_health("//:grade/lint", status: "passed", overrides: { input_fingerprint: "stale-input" })

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to match_array(%w[tests lint])
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to eq([])
      expect(workflow.artifact(described_class::TARGET_HEALTH_FORCED_ARTIFACT_KEY)).to include(
        include(
          "name" => "lint",
          "target_label" => "//:grade/lint",
          "reason" => "target health is unknown",
          "carry_forward_blocked" => true
        )
      )
    end

    it "reruns optional graders instead of carrying them forward from target health" do
      write_config(<<~YAML)
        grade:
          rerun_only_failed: true
          steps:
            - name: tests
              run: bin/rspec
            - name: lint
              run: bin/rubocop
              required: false
      YAML
      create_prior_grader_step(name: "tests", state: "failed")
      create_prior_grader_step(name: "lint", state: "succeeded")
      record_target_health("//:grade/lint", status: "passed")

      build_iteration_two_handler.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to match_array(%w[tests lint])
      expect(workflow.reload.artifact(described_class::CARRIED_FORWARD_ARTIFACT_KEY)).to eq([])
      expect(workflow.artifact(described_class::TARGET_HEALTH_FORCED_ARTIFACT_KEY)).to include(
        include(
          "name" => "lint",
          "required" => false,
          "reason" => "target is optional; only required targets are eligible for carry-forward"
        )
      )
    end

    it "still runs a grader that newly matches when_files_changed this iteration, even though it wasn't active last iteration" do
      write_config(<<~YAML)
        grade:
          rerun_only_failed: true
          steps:
            - name: tests
              run: bin/rspec
            - name: docs
              run: bin/docs-check
              when_files_changed:
                - "docs/**"
      YAML
      # "docs" never had a Step in iteration 1 (its glob didn't match then) —
      # rerun_only_failed must not treat "no prior Step" as "already passed".
      create_prior_grader_step(name: "tests", state: "failed")

      handler2 = build_iteration_two_handler
      stub_changed_files("docs/readme.md")
      handler2.call

      expect(workflow.steps.where(kind: "grader", iteration: 2).map { |s| s.details["name"] }).to match_array(%w[tests docs])
    end
  end
end
