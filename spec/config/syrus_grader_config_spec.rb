# frozen_string_literal: true

require "rails_helper"
require "open3"

RSpec.describe "Syrus grader configuration" do
  ROOT_GRAPH_CACHE = {}

  it "configures five rounds for every built-in review type" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse

    expect(config.adversarial_review.rounds).to eq(5)
    expect(config.security_review.rounds).to eq(5)
    expect(config.visual_review.rounds).to eq(5)
  end

  it "keeps the unland gate fast and smoke-only" do
    plan = LandingGraderPlan.effective(
      RepoGradePlan.for(Rails.root),
      trigger_kind: "unland",
      iteration: 1
    )

    expect(plan.graders.map(&:name)).to eq(%w[
      migration-collisions
      migration-lint
      feature-slugs
      plugin-model-namespaces
      plugin-boundaries
      eager-load
      production-build-boot
      frontend-typecheck
    ])
    expect(plan.graders.find { |grader| grader.name == "frontend-typecheck" }).to have_attributes(
      command: "npm run typecheck",
      required: true
    )
  end

  # The thread budget is checked by spec/bin/check_thread_budget_spec.rb at
  # fixed pod sizes. As a grader its verdict followed whichever worker ran
  # it, so the same commit passed on a small worker and failed on a large one.
  it "does not check the thread budget as a host-dependent grader" do
    commands = RepoGradePlan.for(Rails.root).graders.map(&:command)

    expect(commands.grep(/check-thread-budget/)).to be_empty
  end

  # The migration and boot graders each pay a checkout and bundle check per
  # round; a diff that touches none of their inputs selects none of them,
  # while the unconditional unland smoke graders stay.
  describe "path-filtered infrastructure graders" do
    let(:graph) { TargetGraph::Compiler.compile(Rails.root) }
    let(:filtered) { %w[migration-collisions migration-lint migration-baselines eager-load production-build-boot fresh-production-db-prepare] }

    def selected(changed_files)
      RepoGradePlan.for(Rails.root).graders.map(&:name).select do |name|
        graph.affected("//:grade/#{name}", changed_files: changed_files).affected
      end
    end

    it "skips them all for a frontend-only change" do
      expect(selected([ "app/frontend/routes/Dashboard.tsx" ]) & filtered).to be_empty
      expect(selected([ "app/frontend/routes/Dashboard.tsx" ])).to include("plugin-boundaries", "feature-slugs")
    end

    it "runs the boot graders but not the migration graders for a Ruby change" do
      expect(selected([ "app/models/job.rb" ]) & filtered)
        .to contain_exactly("eager-load", "production-build-boot", "fresh-production-db-prepare")
    end

    it "runs every one of them for a migration" do
      expect(selected([ "db/migrate/20261127000000_add_thing.rb" ]) & filtered).to match_array(filtered)
      expect(selected([ "plugins/coworkers/db/migrate/20261127000000_add_thing.rb" ]) & filtered).to match_array(filtered)
    end
  end

  it "onboards deterministic formatter commands for Syrus workflow autofixes" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse

    expect(config.formatters.map { |formatter| [ formatter.command, formatter.files ] }).to eq(
      [
        [
          "bundle exec rubocop -a",
          [
            "**/*.rb",
            "*.rb",
            ".rubocop.yml"
          ]
        ],
        [
          "npx eslint --fix app/frontend plugins/*/app/frontend",
          [
            "app/frontend/**/*.ts",
            "app/frontend/**/*.tsx",
            "plugins/*/app/frontend/**/*.ts",
            "plugins/*/app/frontend/**/*.tsx",
            "eslint.config.js",
            "eslint-rules/**/*.js"
          ]
        ],
        [
          "npm run format:frontend:changed",
          [
            "app/frontend/**/*.{ts,tsx,js,jsx,json,css,md,yml,yaml}",
            "plugins/*/app/frontend/**/*.{ts,tsx,js,jsx,json,css,md,yml,yaml}",
            "eslint-rules/**/*.js",
            "package.json",
            "package-lock.json",
            "tsconfig.json",
            "vite.config.ts"
          ]
        ],
        [
          "gofmt -w cli plugins/*/cli plugins/*/container",
          [
            "cli/**/*.go",
            "plugins/*/cli/**/*.go",
            "plugins/*/container/**/*.go"
          ]
        ]
      ]
    )
  end

  it "gives Rails-booting plugin model namespace checks enough grader headroom" do
    grader = RepoGradePlan.for(Rails.root).graders.find { |entry| entry.name == "plugin-model-namespaces" }

    expect(grader).not_to be_nil
    expect(grader.timeout_minutes).to eq(3)
  end

  # Shared frontend modules can make Vitest's related-test graph select nearly
  # the full SPA suite while also collecting focused coverage.
  it "gives focused React tests enough time for broad dependency graphs" do
    config = YAML.safe_load_file(Rails.root.join(".syrus.yml"))
    grader = config.fetch("grade").find { |entry| entry["name"] == "react-tests" }

    expect(grader.fetch("focused_timeout_minutes")).to eq(30)
  end

  # Regression: a broad change's focused RSpec selection passed in about 8
  # minutes on a wide worker but timed out at 10 on a narrow one, on every
  # retry, and the grade loop gave up on a passing tree.
  it "gives focused RSpec rounds enough time on a narrow worker" do
    config = YAML.safe_load_file(Rails.root.join(".syrus.yml"))
    grader = config.fetch("grade").find { |entry| entry["name"] == "rspec" }

    expect(grader.fetch("focused_timeout_minutes")).to be >= 20
  end

  it "allows every e2e shard to dismiss failures inherited from the base revision" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    shards = config.grade.steps.select { |step| step.name.start_with?("e2e-") }

    expect(shards.size).to be > 1
    expect(shards.map(&:name)).to match_array((1..shards.size).map { |index| "e2e-#{index}-of-#{shards.size}" })
    shards.each do |grader|
      expect(grader).to have_attributes(
        phases: [ "ci" ],
        failures: "allow_inherited",
        base_retry: SyrusYml::BaseRetry.new(strategy: "full_command", command: nil)
      )
    end
  end

  # Regression: the whole Playwright suite ran as one grader on one worker and
  # took 20-25 minutes against a 25-minute timeout. Every recent main-branch
  # repair timed out on it, which left the repair unable to prove main healthy.
  it "splits the e2e suite into Playwright shards that each run a distinct slice" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    shards = config.grade.steps.select { |step| step.name.start_with?("e2e-") }

    expect(shards.size).to be > 1
    shards.each do |shard|
      slice = shard.name.delete_prefix("e2e-").sub("-of-", "/")
      expect(shard.run).to eq("E2E_ISOLATE=1 bin/test-e2e --shard=#{slice}")
    end
    expect(shards.map(&:when_files_changed).uniq.size).to eq(1)
    expect(shards.map(&:metadata).uniq).to eq([ { "landing_parity" => false } ])
    expect(config.grade.steps.map(&:name)).not_to include("e2e")
  end

  it "resolves every configured Playwright shard exactly once in the grading plan" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    configured = config.grade.steps.map(&:name).grep(/\Ae2e-/)
    resolved = RepoGradePlan.for(Rails.root).graders.map(&:name).grep(/\Ae2e-/)

    expect(configured).not_to be_empty
    expect(resolved).to match_array(configured)
  end

  it "allows time for large diff captures alongside the other browser flows" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    capture_shard = config.grade.steps.find { |step| step.name == "e2e-2-of-3" }

    expect(capture_shard.timeout_minutes).to be >= 15 + 20
  end

  # Regression: undeclared, the browser suite was charged one generic memory
  # unit while it used several gigabytes, and concurrent graders OOM-killed
  # worker pods. A declared working set is what admission reserves.
  it "declares the e2e shards' working set so admission reserves it" do
    shards = RepoGradePlan.for(Rails.root).graders.select { |grader| grader.name.start_with?("e2e-") }

    expect(shards).not_to be_empty
    expect(shards.map { |grader| grader.resources.memory_bytes }).to all(eq(4.gigabytes))
  end

  # Regression: undeclared, each shard counted as one serial core, so
  # whole-host RSpec shards were admitted beside the browser shards on
  # one six-core worker and browser specs timed out mid-flow.
  it "declares the e2e shards' cores so whole-host graders see a host running them as booked" do
    shards = RepoGradePlan.for(Rails.root).graders.select { |grader| grader.name.start_with?("e2e-") }

    expect(shards.map { |grader| grader.resources.cpu }).to all(eq(3))
    expect(shards.map { |grader| grader.resources.unbounded_cpu? }).to all(be(false))
    expect(shards.sum { |grader| grader.resources.cpu }).to be >= 6
  end

  it "gives every CI-mode RSpec shard enough time to finish its serial examples" do
    shards = RepoGradePlan.for(Rails.root).graders.select { |entry| entry.name.start_with?("rspec-ci-") }

    parallel = shards.reject { |grader| grader.name == "rspec-ci-serial" }
    expect(parallel.size).to be > 1
    names = (1..parallel.size).map { |index| "rspec-ci-#{index}-of-#{parallel.size}" }
    expect(shards.map(&:name)).to match_array(names + [ "rspec-ci-serial" ])
    shards.each { |grader| expect(grader).to have_attributes(phases: [ "ci" ], timeout_minutes: 150) }
  end

  # The scenario runner is one spec file that outlasts the focused RSpec
  # budget on its own. Focused review left it to work-engine-simulations, which
  # runs the same file in the same phase under a budget sized for it; otherwise
  # every change to it timed the focused grader out on every retry.
  it "leaves the WorkEngine scenario runner to its dedicated review grader" do
    runner = "spec/services/work_engine/simulation/scenario_runner_spec.rb"
    graders = RepoGradePlan.for(Rails.root).graders
    focused = graders.find { |entry| entry.name == "rspec-focused" }
    simulations = graders.find { |entry| entry.name == "work-engine-simulations" }

    expect(focused.command).to include("focused_exclude", runner)
    expect(simulations.command).to include(runner)
    expect(simulations.phases).to include("review")
    expect(simulations.timeout_minutes).to be > focused.timeout_minutes
    %w[spec/services/work_engine/simulation/scenario_runner_spec.rb app/services/work_engine/simulation/runner.rb].each do |path|
      expect(RepositoryContent::Glob.match?(simulations.when_files_changed, path)).to be(true), path
    end
  end

  # Regression: work-engine-simulations ran the scenario runner spec at
  # landing and in CI while the sharded suite ran the same file in the same
  # round, half an hour of grader time per round spent proving it twice.
  it "runs no core spec file twice in a landing or CI grading round" do
    plan = RepoGradePlan.for(Rails.root)
    repository = Factories.repository
    left_out = rspec_suite_entry.fetch("exclude_paths")

    { "merge_train" => "landing", "main_grader" => "CI" }.each do |trigger_kind, label|
      graders = LandingGraderPlan.effective(plan, trigger_kind: trigger_kind, iteration: 1, repository: repository).graders
      shards = graders.select { |grader| grader.name.start_with?("rspec-ci-") }
      expect(shards).not_to be_empty, "#{label} runs no sharded suite"

      twice = (graders - shards).filter_map do |grader|
        specs = grader.command.to_s.scan(%r{(?<![\w/])spec/[\w/.-]*_spec\.rb}).uniq
        specs.reject! { |spec| left_out.any? { |path| spec == path || spec.start_with?(path) && path.end_with?("/") } }
        "#{grader.name} runs #{specs.join(', ')}" if specs.any?
      end
      expect(twice).to be_empty, "#{label}: the sharded suite already runs every core spec file it does not leave out:\n#{twice.join("\n")}"
    end
  end

  # The repository-wide consistency specs failed more landing rounds than any
  # other specs, often in a round's first minutes, while the round waited half
  # an hour or more for its slowest shard before the landing fix could start.
  # They run in a grader of their own, once per round, which ends a failing
  # landing round at once.
  describe "the consistency grader" do
    let(:plan) { RepoGradePlan.for(Rails.root) }
    let(:consistency) { plan.graders.find { |grader| grader.name == "rspec-consistency" } }
    let(:consistency_entry) { YAML.safe_load_file(Rails.root.join(".syrus.yml")).fetch("grade").find { |entry| entry["name"] == "rspec-consistency" } }

    def round(trigger_kind)
      LandingGraderPlan.effective(plan, trigger_kind: trigger_kind, iteration: 1, repository: Factories.repository).graders
    end

    it "runs exactly the paths the sharded suite leaves out" do
      expect(consistency_entry.fetch("paths")).to match_array(rspec_suite_entry.fetch("exclude_paths"))
      expect(consistency_entry.fetch("paths")).to all(satisfy("exist") { |path| Rails.root.join(path).exist? })
    end

    # The CI suite ran their CI-only examples; nothing else does now.
    it "runs their CI-only examples" do
      expect(consistency.command).to include("RUN_CI_ONLY_SPECS=true bundle exec rspec")
      expect(consistency.command).not_to include("~ci_only")
    end

    it "runs in every round the suite runs in" do
      suite = plan.graders.select { |grader| grader.name == "rspec" || grader.name.start_with?("rspec-focused", "rspec-ci-") }

      expect(suite.flat_map(&:phases).uniq - consistency.phases).to be_empty
      suite.each do |grader|
        expect(grader.when_files_changed - consistency.when_files_changed).to be_empty, "#{grader.name} runs for changes the consistency grader skips"
      end
      %w[merge_train main_grader].each do |trigger_kind|
        expect(round(trigger_kind).map(&:name)).to include("rspec-consistency")
      end
    end

    it "fails a landing round fast, and leaves review and CI rounds every grader's evidence" do
      expect(consistency).to have_attributes(required: true)
      expect(consistency.metadata[GraderFailFast::PHASES_KEY]).to eq([ "landing" ])
      { "merge_train" => "landing", "main_grader" => "ci" }.each do |trigger_kind, phase|
        expect(round(trigger_kind).find { |grader| grader.name == "rspec-consistency" }.metadata).to include("phase" => phase)
      end
      expect(plan.graders.select { |grader| grader.metadata[GraderFailFast::PHASES_KEY].present? }.map(&:name)).to eq([ "rspec-consistency" ])
    end

    # A one-core grader is admitted at once; a CPU-booking one can wait
    # minutes for a host, and the round cannot fail fast before it starts.
    it "books one core" do
      expect(consistency.resources).to be_nil
    end
  end

  it "grades the WorkEngine scenario inputs with the sharded suite once the dedicated grader stops at review" do
    graders = RepoGradePlan.for(Rails.root).graders
    simulations = graders.find { |entry| entry.name == "work-engine-simulations" }
    shard = graders.find { |entry| entry.name == "rspec-ci-1-of-8" }

    expect(simulations.phases).to eq([ "review" ])
    %w[spec/fixtures/work_engine_simulations/stuck_landing.yml bin/simulator app/services/work_engine/reconciler.rb].each do |path|
      expect(RepositoryContent::Glob.match?(simulations.when_files_changed, path)).to be(true), path
      expect(RepositoryContent::Glob.match?(shard.when_files_changed, path)).to be(true), path
    end
  end

  it "selects the core RSpec suite for plugin boot-time Ruby but not plugin app code" do
    rspec = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse.grade.steps.find { |step| step.name == "rspec" }

    expect(RepositoryContent::Glob.match?(rspec.when_files_changed, "plugins/scheduled_tasks/lib/scheduled_tasks/filter_extension.rb")).to be(true)
    expect(RepositoryContent::Glob.match?(rspec.when_files_changed, "plugins/scheduled_tasks/config/routes.rb")).to be(true)
    expect(RepositoryContent::Glob.match?(rspec.when_files_changed, "plugins/scheduled_tasks/app/services/scheduled_tasks/runner.rb")).to be(false)
    expect(RepositoryContent::Glob.match?(rspec.when_files_changed, "plugins/scheduled_tasks/app/frontend/routes/Calendar.tsx")).to be(false)
  end

  it "gives coverage-enabled CI React tests enough time to finish" do
    grader = RepoGradePlan.for(Rails.root).graders.find { |entry| entry.name == "react-tests-ci" }

    expect(grader).to have_attributes(
      phases: [ "ci" ],
      timeout_minutes: 30
    )
  end

  it "enforces the Whisper gateway tests with ffmpeg available" do
    grader = RepoGradePlan.for(Rails.root).graders.find { |entry| entry.name == "whisper-gateway-tests" }

    expect(grader).to have_attributes(
      command: "command -v ffmpeg >/dev/null && cd plugins/whisper_stt/container && GOWORK=off mise exec go@1.26.5 -- go test ./...",
      phases: %w[review landing ci],
      required: true,
      timeout_minutes: 3,
      when_files_changed: [
        "plugins/whisper_stt/container/**/*.go",
        "plugins/whisper_stt/container/go.mod",
        "plugins/whisper_stt/container/Dockerfile",
        "go.work",
        "Dockerfile"
      ]
    )
  end

  it "runs the Whisper image smoke in every grading phase" do
    grader = RepoGradePlan.for(Rails.root).graders.find { |entry| entry.name == "whisper-image-smoke" }

    expect(grader).to have_attributes(
      command: "bin/test-whisper-stt-image",
      phases: %w[review landing ci],
      required: true,
      timeout_minutes: 20,
      when_files_changed: [
        "plugins/whisper_stt/container/**",
        "bin/test-whisper-stt-image",
        "bin/publish-plugin-images"
      ]
    )
  end

  it "renders and schema-validates the Helm chart with both tools required" do
    grader = RepoGradePlan.for(Rails.root).graders.find { |entry| entry.name == "helm-chart" }

    expect(grader).to have_attributes(
      command: "command -v helm >/dev/null && command -v kubeconform >/dev/null && bin/helm-chart-check render",
      phases: %w[review landing ci],
      required: true,
      timeout_minutes: 2,
      when_files_changed: [
        "deploy/helm/**",
        "bin/helm-chart-check",
        "lib/deploy/helm_chart_equivalence.rb"
      ]
    )
  end

  it "selects the Helm chart grader only for chart and chart-check changes" do
    selected = lambda do |changed_files|
      root_graph.affected("//:grade/helm-chart", changed_files: changed_files).affected
    end

    expect(selected.call([ "deploy/helm/syrus/templates/web.yaml" ])).to be(true)
    expect(selected.call([ "bin/helm-chart-check" ])).to be(true)
    expect(selected.call([ "app/models/job.rb" ])).to be(false)
    expect(selected.call([ "app/frontend/routes/Dashboard.tsx" ])).to be(false)
  end

  it "does not keep the old broad Go workspace backstop in the root config" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse

    grader = config.grade.steps.find { |step| step.name == "cli-go-workspace-backstop" }

    expect(grader).to be_nil
  end

  it "declares the root Rails app project while keeping global policy in the root config" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    graph = root_graph

    expect(config.project).to have_attributes(id: "repo", label: "Syrus App", kind: "rails_app")
    expect(config.prepare).to include(
      "bundle config set --local path vendor/bundle",
      "npm ci"
    )
    expect(config.deployment_stages.map(&:name)).to eq(%w[staging production public])

    expect(graph.root_project).to have_attributes(
      id: "repo",
      label: "Syrus App",
      kind: "rails_app",
      path: "",
      owner_config_path: ".syrus.yml"
    )
    expect(graph.root_project.preview).to eq(config.preview)
    expect(graph.root_project.visual_review).to eq(config.visual_review)
    coverage_key = "syrus_coverage.config"
    expect(graph.root_project.plugin_configurations[coverage_key].sources.map(&:artifact))
      .to eq(config.plugin_configurations[coverage_key].sources.map(&:artifact))
    expect(graph.root_project.plugin_configurations[coverage_key].threshold).to eq(config.plugin_configurations[coverage_key].threshold)
  end

  it "declares the CLI project and Go test target in cli/.syrus.yml" do
    config = SyrusYml.new(Rails.root.join("cli/.syrus.yml").read).parse

    expect(config.project).to have_attributes(id: "cli", label: "CLI", kind: "cli")
    expect(config.prepare).to eq([ "GOWORK=off mise exec go@1.26.5 -- go mod download" ])

    grader = config.grade.steps.find { |step| step.name == "go-tests" }
    expect(grader).to have_attributes(
      run: "mise exec go@1.26.5 -- go test ./...",
      phases: %w[review landing ci],
      required: true,
      timeout_minutes: 5,
      when_files_changed: [ "**/*.go", "go.mod", "go.sum", "Makefile" ]
    )
  end

  it "selects independent browser and terminal visual-review targets from the root config" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    targets = config.visual_review.targets

    expect(targets.map(&:provider)).to eq(%w[browser cli_tui])
    expect(RepositoryContent::Glob.match?(config.visual_review.when_files_changed, "cli/cmd/inbox.go")).to be(true)
    expect(RepositoryContent::Glob.match?(config.visual_review.when_files_changed, "app/frontend/routes/JobDetail.tsx")).to be(true)
    expect(RepositoryContent::Glob.match?(config.visual_review.when_files_changed, "README.md")).to be(false)
    browser_notes = targets.find { |target| target.provider == "browser" }.review_notes
    expect(browser_notes).to include("/admin/tool_cards", "running Bash", "exactly one visual line", "automatically needs_work")
    expect(targets.find { |target| target.provider == "cli_tui" }).to have_attributes(
      environment: have_attributes(
        static: {},
        command: have_attributes(
          argv: [ "bin/visual-review-env" ],
          inputs: %w[run_api_endpoint run_api_credential],
          allow_output: %w[SYRUS_CLI_URL SYRUS_CLI_INVOCATION_CONTEXT]
        )
      ),
      build: { "command" => "mise exec go@1.26.5 -- go build -o tmp/syrus-visual-review ./cli" },
      launch: { "command" => "tmp/syrus-visual-review inbox --watch" },
      dimensions: { "columns" => 100, "rows" => 32 },
      when_files_changed: [ "cli/**/*.go" ]
    )

    unavailable_previews = App::VisualReviewProjects::Result.new(choices: [], unavailable_reason: "not_needed")
    selected_for = lambda do |changed_file|
      App::VisualReviewRuntimeTargets.call(
        workspace_path: Rails.root,
        changed_files: [ changed_file ],
        preview_projects: unavailable_previews
      ).map(&:provider)
    end

    expect(selected_for.call("cli/cmd/inbox.go")).to eq([ "cli_tui" ])
    expect(selected_for.call("app/frontend/routes/JobDetail.tsx")).to eq([ "browser" ])
    expect(selected_for.call("README.md")).to be_empty
  end

  it "validates static and generated visual-review environment declarations" do
    config = SyrusYml.new(<<~YAML).parse
      visual_review:
        targets:
          - provider: cli_tui
            environment:
              static:
                APP_MODE: visual-review
                FEATURE_ENABLED: true
              command:
                argv: [bin/review-env]
                inputs: [run_api_endpoint]
                allow_output: [APP_URL]
    YAML

    expect(config.visual_review.targets.first.environment).to have_attributes(
      static: { "APP_MODE" => "visual-review", "FEATURE_ENABLED" => "true" },
      command: have_attributes(argv: [ "bin/review-env" ], inputs: [ "run_api_endpoint" ], allow_output: [ "APP_URL" ])
    )

    [
      "static: { PATH: /tmp/bin }",
      "static: { BAD-NAME: value }",
      "static: { NESTED: { value: no } }",
      "command: { argv: [bin/env], allow_output: [LD_PRELOAD] }"
    ].each do |environment|
      expect do
        SyrusYml.new(<<~YAML).parse
          visual_review:
            targets:
              - provider: cli_tui
                environment:
                  #{environment}
        YAML
      end.to raise_error(SyrusYml::ParseError)
    end
  end

  it "requires adversarial review to enforce the collapsed tool-card design lock" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    criteria = config.adversarial_review.criteria.join("\n")

    expect(criteria).to include(
      "collapsed tool-card header",
      "one visual line",
      "hides or stacks pills",
      "fixture manipulation",
      "explicit written approval from Thomas Kadauke"
    )
  end

  it "requires adversarial review to verify claims made by Lean models" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    criterion = config.adversarial_review.criteria.find { |entry| entry.include?("every schedule") }

    expect(criterion).to include(
      "plugins/*/formal/",
      "every schedule",
      "counterexample",
      "state its bound",
      "mirrored Ruby method",
      "Reject sorry, admit, new axioms",
      "Pure decisions need conformance",
      "against the real Ruby",
      "done means"
    )
  end

  it "fails clearly for malformed or unavailable terminal visual-review configuration" do
    config = <<~YAML
      visual_review:
        targets:
          - name: CLI TUI
            provider: cli_tui
            dimensions: { columns: 80, rows: 32 }
    YAML
    expect { SyrusYml.new(config).parse }.not_to raise_error
    expect { SyrusYml.new(config.sub("columns: 80", "columns: 0")).parse }.to raise_error(SyrusYml::ParseError)

    target = App::VisualReviewRuntimeTargets.call(
      workspace_path: Rails.root,
      changed_files: [ "cli/cmd/inbox.go" ],
      preview_projects: App::VisualReviewProjects::Result.new(choices: [], unavailable_reason: "not_needed")
    ).sole
    run = Factories.job.runs.last
    unavailable = RuntimeSessionProviders::ConfigurationError.new
    allow(RuntimeSessionProviders).to receive(:for).and_call_original
    allow(RuntimeSessionProviders).to receive(:for).with("cli_tui").and_raise(unavailable)

    expect { VisualReviewRuntimeSession.new(run: run, target: target).start! }
      .to raise_error(RuntimeSessionProviders::ConfigurationError) { |error| expect(error).to equal(unavailable) }
    expect(run.runtime_sessions).to be_empty
  end

  it "declares the desktop project and scoped desktop validation targets in desktop/.syrus.yml" do
    config = SyrusYml.new(Rails.root.join("desktop/.syrus.yml").read).parse

    expect(config.project).to have_attributes(id: "desktop", label: "Desktop App", kind: "desktop_app")
    expect(config.prepare).to eq([ "npm ci" ])
    expect(config.preview.start).to eq("npm exec vite -- --host 0.0.0.0 --port $PORT")
    expect(config.visual_review).to have_attributes(enabled: true, rounds: 2)
    expect(config.plugin_configurations["syrus_coverage.config"].sources.first.artifact).to eq("coverage/lcov.info")

    graph = root_graph
    expect(graph.target("//desktop:renderer-build").command).to eq("npm run build:renderer")
    expect(graph.target("//desktop:main-build").command).to eq("npm run build:main")

    grader = config.grade.steps.find { |step| step.name == "typecheck" }
    expect(grader).to have_attributes(
      run: "npm --prefix desktop run typecheck",
      phases: %w[review landing ci],
      required: true,
      timeout_minutes: 10
    )
    expect(grader.when_files_changed).to include("src/**/*.ts", "electron/**/*.ts", "package-lock.json")
  end

  it "selects the CLI target and the executable root backstop for core CLI changes" do
    graph = root_graph

    cli_prepare = graph.target("//cli:prepare")
    cli_tests = graph.affected("//cli:grade/go-tests", changed_files: [ "cli/cmd/jobs.go" ])

    expect(cli_prepare.command).to eq("GOWORK=off mise exec go@1.26.5 -- go mod download")
    expect(cli_tests.affected).to be(true)
  end

  # A plugin CLI module that replaces the core CLI module with a relative path
  # builds against the core module's requirements, so a core CLI dependency
  # bump can leave the plugin's go.mod untidy. Landing must then run the
  # plugin's Go tests too, not only the core CLI's.
  it "selects plugin Go tests whose module replaces the core CLI module when the core CLI changes" do
    graph = root_graph
    plugin_modules = Dir[Rails.root.join("plugins/*/cli/go.mod")].select do |go_mod|
      File.read(go_mod).match?(%r{^replace\s+github\.com/tkadauke/syrus/cli\s+=>\s+\.\./\.\./\.\./cli\s*$})
    end
    expect(plugin_modules).not_to be_empty

    plugin_modules.each do |go_mod|
      plugin = Pathname.new(go_mod).relative_path_from(Rails.root).each_filename.to_a[1]
      label = "//plugins/#{plugin}:grade/go-tests"

      # Selected through the plugin module's own `replace` directive, not only
      # through an explicitly declared `deps:` edge.
      expect(graph.target(label).source_scope).to include("cli/go.mod", "cli/go.sum", "cli/**/*.go")
      expect(graph.affected(label, changed_files: [ "cli/go.mod" ]).affected).to be(true), "#{label} not selected for cli/go.mod"
      expect(graph.affected(label, changed_files: [ "cli/go.sum" ]).affected).to be(true), "#{label} not selected for cli/go.sum"
      expect(graph.affected(label, changed_files: [ "app/models/job.rb" ]).affected).to be(false)
    end
  end

  it "keeps the CLI prepare target from mutating Go workspace sums" do
    skip "mise is required for the configured CLI prepare target" unless system("command -v mise >/dev/null 2>&1")

    config = SyrusYml.new(Rails.root.join("cli/.syrus.yml").read).parse
    command = config.prepare.fetch(0)

    Dir.mktmpdir("syrus-cli-prepare-hermetic") do |dir|
      tmp = Pathname.new(dir)
      copy_cli_prepare_fixture(tmp)

      system("git", "init", "-q", "-b", "main", chdir: tmp.to_s, exception: true)
      system("git", "config", "user.email", "test@example.com", chdir: tmp.to_s, exception: true)
      system("git", "config", "user.name", "Test", chdir: tmp.to_s, exception: true)
      system("git", "add", ".", chdir: tmp.to_s, exception: true)
      system("git", "commit", "-q", "-m", "prepare fixture", chdir: tmp.to_s, exception: true)

      output, status = Open3.capture2e("bash", "-lc", command, chdir: tmp.join("cli").to_s)
      expect(status).to be_success, output

      status_output, status_check = Open3.capture2e("git", "status", "--porcelain", "--", "go.work.sum", "cli/go.sum", chdir: tmp.to_s)
      expect(status_check).to be_success, status_output
      expect(status_output).to eq("")
    end
  end

  it "selects the union of Rails app and CLI project primitives for mixed app and CLI changes" do
    graph = root_graph
    changed_files = [ "app/services/target_graph.rb", "cli/cmd/jobs.go" ]

    app_focused_specs = graph.affected("//:grade/rspec-focused", changed_files: changed_files)
    cli_tests = graph.affected("//cli:grade/go-tests", changed_files: changed_files)

    expect(app_focused_specs.affected).to be(true)
    expect(app_focused_specs.target.project_id).to eq("repo")
    expect(cli_tests.affected).to be(true)
    expect(cli_tests.target.project_id).to eq("cli")
  end

  it "selects desktop targets without treating the root React grader as a desktop backstop" do
    graph = root_graph

    typecheck = graph.affected("//desktop:grade/typecheck", changed_files: [ "desktop/src/App.tsx" ])
    renderer_build = graph.affected("//desktop:renderer-build", changed_files: [ "desktop/src/App.tsx" ])
    root_react_focused = graph.affected("//:grade/react-tests-focused", changed_files: [ "desktop/src/App.tsx" ])

    expect(graph.project("desktop")).to have_attributes(
      label: "Desktop App",
      kind: "desktop_app",
      path: "desktop",
      owner_config_path: "desktop/.syrus.yml"
    )
    expect(typecheck.affected).to be(true)
    expect(renderer_build.affected).to be(true)
    expect(root_react_focused.affected).to be(false)
  end

  it "selects the union of Rails app and desktop project primitives for mixed app and desktop changes" do
    graph = root_graph
    changed_files = [ "app/frontend/routes/Dashboard.tsx", "desktop/src/App.tsx" ]

    app_visual = App::VisualReviewProjects.call(workspace_path: Rails.root, changed_files: changed_files)
    app_react_focused = graph.affected("//:grade/react-tests-focused", changed_files: changed_files)
    desktop_typecheck = graph.affected("//desktop:grade/typecheck", changed_files: changed_files)
    desktop_renderer_build = graph.affected("//desktop:renderer-build", changed_files: changed_files)

    expect(app_visual.choices.map(&:id)).to match_array(%w[repo desktop])
    expect(app_react_focused.affected).to be(true)
    expect(app_react_focused.reason).to eq("own source scope matched a changed file")
    expect(desktop_typecheck.affected).to be(true)
    expect(desktop_renderer_build.affected).to be(true)
  end

  it "scopes root framework graders to the root Syrus app project" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    rspec = config.grade.steps.find { |step| step.name == "rspec" }
    rspec_focused = config.grade.steps.find { |step| step.name == "rspec-focused" }
    grader = config.grade.steps.find { |step| step.name == "react-tests-focused" }

    # The generated catalogs are inputs to the suite, not only its output:
    # spec/docs/surface_catalogs_spec.rb and spec/docs/metrics_catalog_spec.rb
    # read them and fail on drift, so a docs-only diff must not skip rspec.
    catalog_scope = %w[
      config/syrus_docs/**/*.md
      docs/engineering/**/*.md
      website/src/content/docs/generated/**/*.md
      docs/metrics-catalog.md
    ]
    # Plugin boot-time Ruby registers into core registries the suite asserts.
    plugin_boot_scope = %w[plugins/*/lib/**/*.rb plugins/*/config/**/*.rb]
    # The scenario runner spec's inputs outside Ruby: at landing and in CI
    # only this suite runs it.
    simulation_scope = %w[spec/fixtures/work_engine_simulations/** bin/simulator]
    core_scope = %w[app/**/*.rb lib/**/*.rb spec/**/*.rb] + plugin_boot_scope + catalog_scope + simulation_scope
    expect(rspec.when_files_changed).to eq(core_scope)
    expect(rspec_focused.when_files_changed).to eq(core_scope)
    expect(grader.when_files_changed).to eq([
      "app/frontend/**/*.js",
      "app/frontend/**/*.jsx",
      "app/frontend/**/*.ts",
      "app/frontend/**/*.tsx",
      "package.json",
      "package-lock.json",
      "tsconfig.json",
      "vite.config.ts"
    ])
  end

  it "expands work-engine simulations as one fixed full-path RSpec grader" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    matching_graders = config.grade.steps.select { |step| step.name.start_with?("work-engine-simulations") }
    grader = matching_graders.sole
    target = root_graph.target("//:grade/work-engine-simulations")

    expect(grader).to have_attributes(
      phases: %w[review],
      required: true,
      timeout_minutes: 30,
      failures: "allow_inherited",
      base_retry: SyrusYml::BaseRetry.new(strategy: "plugin", command: nil),
      junit_output: ".syrus/grade-output/work-engine-simulations-junit.xml"
    )
    expect(grader.run).to include("bundle exec rspec")
    expect(grader.run).to include("spec/services/work_engine/simulation/scenario_runner_spec.rb")
    expect(grader.run).not_to include("bin/simulator")
    expect(grader.run).not_to include(".syrus/rspec-focused-files")
    expect(grader.run).not_to include("RUN_CI_ONLY_SPECS=true")
    expect(grader.metadata).to include(
      "grader_type" => "rspec",
      "grader_framework" => "rspec",
      "grader_mode" => "full",
      "result_outputs" => [
        { "artifact" => ".syrus/grade-output/work-engine-simulations-junit.xml", "format" => "junit" }
      ]
    )
    expect(grader.when_files_changed).to include(
      "app/services/work_engine/**",
      "spec/services/work_engine/**",
      "spec/fixtures/work_engine_simulations/**"
    )
    expect(target).to have_attributes(
      command: grader.run,
      phases: %w[review],
      required: true,
      timeout_minutes: 30
    )
    expect(target.metadata).to include(
      "junit_output" => ".syrus/grade-output/work-engine-simulations-junit.xml",
      "base_retry" => { strategy: "plugin", command: nil },
      "grader_type" => "rspec",
      "grader_mode" => "full"
    )
  end

  # Regression: the coworkers plugin's RSpec grader ran at the default
  # 15-minute limit, which its suite now reaches on one CPU, so passing runs
  # timed out and failed merge trains.
  it "gives the coworkers plugin's RSpec grader room for its suite" do
    %w[ruby javascript].each { |plugin_name| PluginRecord.find_by!(name: plugin_name).update!(enabled: true) }
    Syrus::PluginRegistry.clear_plugin_record_cache!

    expect(root_graph.target("//plugins/coworkers:grade/rspec").timeout_minutes).to be >= 30
  end

  # Regression: the monitors plugin's RSpec grader ran at the default
  # 15-minute limit; a change adding monitors specs pushed its focused suite
  # past it, so the grader timed out on every attempt.
  it "gives the monitors plugin's RSpec grader room for its suite" do
    %w[ruby javascript].each { |plugin_name| PluginRecord.find_by!(name: plugin_name).update!(enabled: true) }
    Syrus::PluginRegistry.clear_plugin_record_cache!

    expect(root_graph.target("//plugins/monitors:grade/rspec").timeout_minutes).to be >= 30
  end

  # Regression: on the one core a plugin grader received, the
  # main_branch_health plugin's CI suite took 20-25 minutes and was the last
  # grader to finish in many landing rounds.
  it "runs the main_branch_health plugin's RSpec suite on parallel workers" do
    %w[ruby javascript].each { |plugin_name| PluginRecord.find_by!(name: plugin_name).update!(enabled: true) }
    Syrus::PluginRegistry.clear_plugin_record_cache!

    %w[rspec rspec-ci].each do |name|
      grader = root_graph.target("//plugins/main_branch_health:grade/#{name}")
      expect(grader.command).to include("bundle exec parallel_rspec"), name
      # Several cores, without waiting for a host with half its cores free.
      expect(grader.resources.cpu).to be > 1
      expect(grader.resources).not_to be_unbounded_cpu
    end
    # Its CI-only examples run in the parallel pass rather than a serial one.
    expect(root_graph.target("//plugins/main_branch_health:grade/rspec-ci").command)
      .to include("RSPEC_TAG_ARGS=--tag\\ \\~syrus_no_such_tag RUN_CI_ONLY_SPECS=true bundle exec parallel_rspec")
  end

  it "declares every bundled plugin as an individual plugin project with a local grader" do
    # Typed graders are resolved through enabled plugin providers. Establish
    # that prerequisite here instead of inheriting mutable suite-wide plugin
    # record state from examples that exercise enable and disable cascades.
    %w[ruby javascript].each do |plugin_name|
      PluginRecord.find_by!(name: plugin_name).update!(enabled: true)
    end
    Syrus::PluginRegistry.clear_plugin_record_cache!

    graph = root_graph
    plugin_dirs = Rails.root.join("plugins").children.select(&:directory?).map { |path| path.basename.to_s }.sort
    frontend_test_plugins = plugin_dirs.select do |plugin|
      Dir.glob(Rails.root.join("plugins/#{plugin}/app/frontend/**/*.{test,spec}.{ts,tsx}").to_s, File::FNM_EXTGLOB).any?
    end

    plugin_projects = graph.projects.values.select { |project| project.kind == "plugin" }

    expect(plugin_projects.map(&:id).sort).to eq(plugin_dirs)
    plugin_projects.each do |project|
      expect(project.path).to eq("plugins/#{project.id}")
      expect(project.owner_config_path).to eq("plugins/#{project.id}/.syrus.yml")

      grader = graph.target("//plugins/#{project.id}:grade/rspec")
      expect(grader).not_to be_nil
      expect(grader.project_id).to eq(project.id)
      expect(grader.command).to include("bundle exec rspec")
      expect(grader.source_scope).to include(
        "plugins/#{project.id}/**/*.rb",
        "plugins/#{project.id}/*.gemspec"
      )

      vitest = graph.target("//plugins/#{project.id}:grade/vitest")
      if frontend_test_plugins.include?(project.id)
        expect(vitest).not_to be_nil
        expect(vitest.project_id).to eq(project.id)
        expect(vitest.command).to include("run_vitest run plugins/#{project.id}/app/frontend")
        expect(vitest.metadata["junit_output"]).to eq(".syrus/grade-output/plugins-#{project.id}-vitest-junit.xml")
        expect(vitest.source_scope).to include(
          "plugins/#{project.id}/**/*.ts",
          "plugins/#{project.id}/**/*.tsx",
          "plugins/#{project.id}/package.json"
        )
        expect(vitest.dependencies).to eq([ TargetGraph.root_label ])
      else
        expect(vitest).to be_nil
      end

      # A plugin's Go lives in an independently shipped executable module
      # (cli/) or in its service container (container/). Neither is imported
      # by the core CLI.
      go_tests = graph.target("//plugins/#{project.id}:grade/go-tests")
      go_dir = %w[cli container].find { |dir| Rails.root.join("plugins/#{project.id}/#{dir}/go.mod").exist? }
      if go_dir
        expect(go_tests).not_to be_nil
        expect(go_tests.command).to include("cd plugins/#{project.id}/#{go_dir} && ")
        expect(go_tests.command).to include("go test ./...")
        expect(go_tests.command).to include("{ go list ./... >/dev/null 2>&1 || export GOWORK=off; }")
        expect(go_tests.command).to end_with("go test ./...'")
        expect(go_tests.source_scope).to include(
          "plugins/#{project.id}/#{go_dir}/**/*.go",
          "plugins/#{project.id}/#{go_dir}/go.mod"
        )
      else
        expect(go_tests).to be_nil
      end
    end
  end

  it "uses plugin dependency declarations as target graph dependency edges" do
    graph = root_graph

    expect(graph.affected("//plugins/rails:grade/rspec", changed_files: [ "plugins/ruby/lib/ruby.rb" ])).to have_attributes(
      affected: true,
      reason: "dependency //plugins/ruby:grade/rspec source scope matched a changed file"
    )
    expect(graph.affected("//plugins/django:grade/rspec", changed_files: [ "plugins/python/lib/python.rb" ])).to have_attributes(
      affected: true,
      reason: "dependency //plugins/python:grade/rspec source scope matched a changed file"
    )
    expect(graph.affected("//plugins/runtime_terminal:grade/rspec", changed_files: [ "plugins/terminal/lib/terminal.rb" ])).to have_attributes(
      affected: true,
      reason: "dependency //plugins/terminal:grade/rspec source scope matched a changed file"
    )
  end

  it "gives the main branch health suite enough time to finish" do
    grader = root_graph.target("//plugins/main_branch_health:grade/rspec")

    expect(grader.timeout_minutes).to eq(30)
  end

  # A plugin grader's only other edges are its sibling plugins and `//:repo`,
  # whose empty source scope TargetGraph#affected ignores on purpose. So
  # without this one, editing the very extension point a plugin implements
  # selected no plugin grader at all, and a broken plugin landed green.
  it "selects every plugin's specs when the core plugin API changes" do
    graph = root_graph
    plugin_rspec_labels = Dir[Rails.root.join("plugins/*/.syrus.yml")].map do |path|
      "//plugins/#{File.basename(File.dirname(path))}:grade/rspec"
    end

    expect(plugin_rspec_labels.size).to be >= 40
    [ "lib/syrus/plugin/test_evidence.rb", "lib/syrus/plugin_registry.rb", "lib/syrus/plugin/manifest.rb" ].each do |file|
      expect(graph.affected("//plugins/test_insights:grade/rspec", changed_files: [ file ])).to have_attributes(
        affected: true,
        reason: "dependency //:plugin-api source scope matched a changed file"
      )
    end
    plugin_rspec_labels.each do |label|
      expect(graph.affected(label, changed_files: [ "lib/syrus/plugin/manifest.rb" ]).affected).to be(true), label
    end

    # Narrow on purpose: ordinary core code is not the plugin contract, and
    # putting it in scope would run every plugin's specs on nearly every PR.
    expect(graph.affected("//plugins/test_insights:grade/rspec", changed_files: [ "app/models/job.rb" ]).affected).to be(false)
  end

  it "scopes the website build grader to website and website deploy changes" do
    config = SyrusYml.new(Rails.root.join("website/.syrus.yml").read, project_path: "website").parse
    graph = root_graph
    grader = config.grade.steps.find { |step| step.name == "build" }

    expect(grader.when_files_changed).to contain_exactly("**/*")
    expect(graph.affected("//website:grade/build", changed_files: [ "website/src/site-pages/Home.tsx" ]).affected).to be(true)
    expect(graph.affected("//website:grade/build", changed_files: [ ".github/workflows/deploy-website.yml" ])).to have_attributes(
      affected: true,
      reason: "dependency //:website-deploy-workflow source scope matched a changed file"
    )
    expect(graph.affected("//website:grade/build", changed_files: [ "app/models/job.rb" ]).affected).to be(false)
  end

  it "selects the Website preview and relative visual-review policy only for rendered website changes" do
    config = SyrusYml.new(Rails.root.join("website/.syrus.yml").read, project_path: "website").parse
    graph = root_graph
    website = graph.project("website")

    expect(website).to have_attributes(
      label: "Website",
      path: "website",
      owner_config_path: "website/.syrus.yml"
    )
    expect(website.preview).to eq(config.preview)
    expect(website.preview).to have_attributes(
      start: "npm run dev -- --hostname 0.0.0.0 --port $PORT",
      health_check: "/"
    )
    expect(website.visual_review).to eq(config.visual_review)
    expect(website.visual_review).to have_attributes(enabled: true, rounds: 2)
    expect(website.visual_review.when_files_changed).to include(
      "src/app/**/*",
      "src/content/docs/**/*.md",
      "src/content/blog/**/*.md",
      "components/**/*",
      "lib/locales.ts",
      "lib/marketing.ts",
      "public/**/*",
      "package.json",
      "package-lock.json",
      "scripts/sync-plugin-icons.mjs"
    )

    docs_review = App::VisualReviewProjects.call(
      workspace_path: Rails.root,
      changed_files: [ "website/src/content/docs/dogfooding.md" ]
    )
    expect(docs_review.choices.map(&:id)).to eq([ "website" ])
    expect(docs_review.when_files_changed).to include(
      "website/src/content/docs/**/*.md",
      "website/components/**/*"
    )
    expect(docs_review.seed_notes).to include("/docs/dogfooding", "/de/", "/blog")
    expect(RepositoryContent::Glob.match?(docs_review.when_files_changed, "website/src/content/docs/dogfooding.md")).to be(true)
    expect(RepositoryContent::Glob.match?(docs_review.when_files_changed, "website/package-lock.json")).to be(true)
    expect(RepositoryContent::Glob.match?(docs_review.when_files_changed, "website/scripts/sync-plugin-icons.mjs")).to be(true)
    expect(RepositoryContent::Glob.match?(docs_review.when_files_changed, "website/lib/marketing.test.ts")).to be(false)

    backend_review = App::VisualReviewProjects.call(
      workspace_path: Rails.root,
      changed_files: [ "app/models/job.rb" ]
    )
    expect(backend_review.choices.map(&:id)).to eq([ "repo" ])
  end

  # migration-baselines ran `bin/rails db:create` with no bundle installed and
  # died in two seconds with "Could not find rails-8.1.3.1, propshaft-...",
  # i.e. the whole bundle missing. It is a REQUIRED grader in the landing and
  # ci phases, so it held main red and blocked landing. It only ever passed
  # when some earlier grader happened to install the bundle first -- an
  # ordering dependency, not a contract.
  it "makes every Rails-booting grader install its own bundle" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse

    rails_booting = config.grade.steps.select do |step|
      step.run.to_s.match?(%r{bin/check-primary-migration-baselines|bin/check-plugin-model-namespaces|bin/check-plugin-boundaries|bin/rails|bin/rspec})
    end

    expect(rails_booting).not_to be_empty
    missing = rails_booting.reject { |step| step.run.include?("bundle check") || step.run.include?("bundle install") }

    expect(missing.map(&:name)).to eq([]),
      "these graders boot Rails but never install a bundle, so they depend on " \
      "another grader having run first: #{missing.map(&:name).join(', ')}"
  end

  it "gives the full-tree plugin boundary audit enough time under shared-worker load" do
    config = SyrusYml.new(Rails.root.join(".syrus.yml").read).parse
    grader = config.grade.steps.find { |step| step.name == "plugin-boundaries" }

    expect(grader.timeout_minutes).to be >= 8
  end

  def rspec_suite_entry
    YAML.safe_load_file(Rails.root.join(".syrus.yml")).fetch("grade").find { |entry| entry["name"] == "rspec" }
  end

  def root_graph
    enabled_plugins = PluginRecord.order(:name).select(&:effective_enabled?).map(&:name)
    ROOT_GRAPH_CACHE[enabled_plugins] ||= TargetGraph::Compiler.compile(Rails.root)
  end

  def copy_cli_prepare_fixture(destination)
    copy_files(destination, "cli", %w[go.mod go.sum])
  end

  def copy_files(destination, directory, filenames)
    filenames.each do |filename|
      source = Rails.root.join(directory, filename)
      target = destination.join(directory, filename)
      FileUtils.mkdir_p(target.dirname)
      FileUtils.cp(source, target)
    end
  end
end
