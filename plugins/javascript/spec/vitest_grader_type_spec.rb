require "rails_helper"
require "open3"
require "tmpdir"
require "fileutils"

RSpec.describe JavaScript::VitestGraderType do
  def by_mode(steps, mode)
    steps.select { |step| step.metadata["grader_mode"] == mode }.sole
  end

  it "registers the vitest type name" do
    expect(described_class.type_name).to eq("vitest")
  end

  it "generates a focused command whose embedded ruby selector survives .squish intact" do
    Dir.mktmpdir do |dir|
      run_git = ->(*args) { Open3.capture3("git", "-C", dir, *args) }
      run_git.call("init", "-q", "-b", "main")
      run_git.call("config", "user.email", "test@example.com")
      run_git.call("config", "user.name", "Test")
      run_git.call("config", "commit.gpgsign", "false")
      File.write(File.join(dir, "README.md"), "base\n")
      run_git.call("add", "-A")
      run_git.call("commit", "-q", "-m", "base")
      run_git.call("checkout", "-q", "-b", "feature")
      FileUtils.mkdir_p(File.join(dir, "app/frontend/components"))
      File.write(File.join(dir, "app/frontend/components/Widget.tsx"), "export const Widget = () => null;\n")
      run_git.call("add", "-A")
      run_git.call("commit", "-q", "-m", "feature")

      command = by_mode(described_class.grade_steps(config: {}, default_failures: "strict"), "focused").run
      selector = command[command.index("ruby -e ")...command.index(" > .syrus/vitest-focused-files")]

      stdout, stderr, status = Open3.capture3("bash", "-c", selector, chdir: dir)

      expect(status).to be_success, "expected the focused-file selector to run without a shell/ruby syntax error, got:\n#{stderr}"
      expect(stdout).to include("app/frontend/components/Widget.tsx")
    end
  end

  it "expands to typed focused review, full landing, and ci graders" do
    steps = described_class.grade_steps(config: {}, default_failures: "strict")

    full = by_mode(steps, "full")
    focused = by_mode(steps, "focused")
    ci = by_mode(steps, "ci")
    expect(full.name).to eq("vitest")
    expect(focused.name).to eq("vitest-focused")
    expect(ci.name).to eq("vitest-ci")
    expect(full.run).to include("run_vitest run app/frontend src test tests __tests__")
    expect(full.run).to include("run_package_script typecheck")
    expect(full.phases).to eq(%w[landing])
    expect(full.junit_output).to eq(".syrus/grade-output/vitest-junit.xml")
    expect(full.base_retry).to eq(Syrus::Host::GraderBaseRetry.new(strategy: "plugin", command: nil))
    expect(full.metadata).to include(
      "grader_type" => "vitest",
      "grader_framework" => "vitest",
      "grader_mode" => "full"
    )

    expect(focused.run).to include(".syrus/vitest-focused-files")
    expect(focused.run).to include("run_vitest related --run --passWithNoTests")
    expect(focused.phases).to eq(%w[review])
    expect(focused.when_files_changed).to include("**/*.js", "**/*.jsx", "**/*.ts", "**/*.tsx")
    expect(focused.when_files_changed).not_to include("app/frontend/**/*.ts", "desktop/src/**/*.tsx")
    expect(focused.metadata["grader_mode"]).to eq("focused")

    expect(ci.run).to include("run_vitest run app/frontend src test tests __tests__")
    expect(ci.phases).to eq(%w[ci])
    expect(ci.metadata["grader_mode"]).to eq("ci")
  end

  # Regression: a serial focused run over a shared component timed out at 20
  # minutes on every iteration, and each timeout cost the Job a repair round.
  it "asks for every core in every mode, focused included" do
    steps = described_class.grade_steps(config: {}, default_failures: "strict")

    expect(steps).not_to be_empty
    expect(steps.map(&:resources)).to all(eq(GraderResourceRequest.new(cpu: GraderResourceRequest::ALL, cpu_min: 2)))
  end

  it "lets an explicit resources declaration win" do
    steps = described_class.grade_steps(config: { "resources" => { "cpu" => 3 } }, default_failures: "strict")

    expect(steps).not_to be_empty
    expect(steps.map { |step| step.resources&.cpu }).to all(eq(3))
  end

  it "sizes Vitest workers from the resource grant without baking a host width into the command" do
    command = by_mode(described_class.grade_steps(config: {}, default_failures: "strict"), "ci").run

    # Start from an environment with neither variable: this spec itself runs
    # inside a grader, which exports SYRUS_PROCESS_PARALLELISM.
    unset = { "SYRUS_PROCESS_PARALLELISM" => nil, "VITEST_MAX_WORKERS" => nil }
    expand = lambda do |env|
      Dir.mktmpdir do |dir|
        stub = 'npx() { printf "%s\\n" "$@"; }'
        stdout, stderr, status = Open3.capture3(unset.merge(env), "bash", "-c", "#{stub}; #{command}", chdir: dir)
        expect(status).to be_success, stderr
        args = stdout.lines.map(&:strip)
        args.fetch(args.index("--maxWorkers") + 1)
      end
    end
    expect(expand.call("SYRUS_PROCESS_PARALLELISM" => "5")).to eq("5")
    expect(expand.call("SYRUS_PROCESS_PARALLELISM" => "5", "VITEST_MAX_WORKERS" => "3")).to eq("3")
    expect(expand.call({})).to eq("2")
  end

  it "synthesizes mode-aware operator-facing display names by default" do
    steps = described_class.grade_steps(config: {}, default_failures: "strict")

    expect(by_mode(steps, "full").display_name).to eq("Vitest")
    expect(by_mode(steps, "focused").display_name).to eq("Vitest (focused)")
    expect(by_mode(steps, "ci").display_name).to eq("Vitest (CI)")
  end

  it "maps unland to the focused command without selecting the full command" do
    steps = described_class.grade_steps(config: { "phases" => %w[unland] }, default_failures: "strict")

    expect(steps.select { |step| step.phases.any? }.map(&:name)).to eq([ "vitest-focused" ])
    expect(steps.map { |entry| [ entry.name, entry.phases, entry.metadata["grader_mode"] ] }).to include(
      [ "vitest", [], "full" ],
      [ "vitest-focused", %w[unland], "focused" ],
      [ "vitest-ci", [], "ci" ]
    )
  end

  it "lets an explicit display_name override the generated default" do
    steps = described_class.grade_steps(config: { "display_name" => "Frontend suite" }, default_failures: "strict")

    expect(steps.map(&:name)).to include("vitest", "vitest-focused", "vitest-ci")
    expect(steps).to all(have_attributes(display_name: "Frontend suite"))
  end

  it "uses configured project scope for every generated grader" do
    steps = described_class.grade_steps(
      config: { "when_files_changed" => [ "app/frontend/**/*.ts", "app/frontend/**/*.tsx" ] },
      default_failures: "strict"
    )

    expect(steps.map(&:name)).to include("vitest", "vitest-focused", "vitest-ci")
    expect(steps).to all(have_attributes(when_files_changed: [ "app/frontend/**/*.ts", "app/frontend/**/*.tsx" ]))
  end

  it "uses root-relative test paths and unique artifacts for nested projects" do
    steps = described_class.grade_steps(
      config: { "_syrus_project_path" => "plugins/example" },
      default_failures: "strict"
    )

    full = by_mode(steps, "full")
    focused = by_mode(steps, "focused")
    expect(full.run).to include("run_vitest run plugins/example/app/frontend plugins/example/src")
    expect(full.junit_output).to eq(".syrus/grade-output/plugins-example-vitest-junit.xml")
    expect(focused.run).to include("plugins/example")
    expect(focused.junit_output).to eq(".syrus/grade-output/plugins-example-vitest-focused-junit.xml")
    expect(full.when_files_changed).to include("**/*.ts", "package.json")
    expect(steps).to all(satisfy { |step| step.metadata["project_path"] == "plugins/example" })
  end

  it "uses configured test paths for full and ci modes" do
    steps = described_class.grade_steps(
      config: { "paths" => [ "app/frontend", "plugins/*/app/frontend" ] },
      default_failures: "strict"
    )

    expect(by_mode(steps, "full").run).to include("run_vitest run app/frontend plugins/\\*/app/frontend")
    expect(by_mode(steps, "focused").run).to include("run_vitest related --run --passWithNoTests")
    expect(by_mode(steps, "ci").run).to include("run_vitest run app/frontend plugins/\\*/app/frontend")
  end

  it "keeps the focused selector as valid Ruby after shell escaping" do
    command = by_mode(described_class.grade_steps(config: {}, default_failures: "strict"), "focused").run
    script_arg = command.match(/ruby -e (?<script>.+?) > \.syrus\/vitest-focused-files/m)[:script]
    script = Shellwords.split(script_arg).sole

    expect { RubyVM::InstructionSequence.compile(script) }.not_to raise_error
    Dir.mktmpdir do |dir|
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script, chdir: dir)
      expect(status).to be_success, stderr
      expect(stdout).to be_empty
    end
  end

  it "passes configured target dependencies through to every generated grader" do
    steps = described_class.grade_steps(
      config: { "deps" => [ "//plugins/browser:grade/vitest" ] },
      default_failures: "strict"
    )

    expect(steps.map(&:name)).to include("vitest", "vitest-focused", "vitest-ci")
    expect(steps).to all(have_attributes(deps: [ "//plugins/browser:grade/vitest" ]))
  end

  it "allows a custom name prefix, timeout, and required flag" do
    steps = described_class.grade_steps(
      config: { "name" => "frontend", "required" => false, "timeout_minutes" => 20 },
      default_failures: "strict"
    )

    expect(steps.map(&:name)).to include("frontend", "frontend-focused", "frontend-ci")
    expect(steps).to all(have_attributes(name: start_with("frontend"), required: false, timeout_minutes: 20))
  end

  it "supports per-mode timeout overrides" do
    steps = described_class.grade_steps(
      config: { "timeout_minutes" => 20, "focused_timeout_minutes" => 5 },
      default_failures: "strict"
    )

    expect(steps.map(&:name)).to include("vitest", "vitest-focused", "vitest-ci")
    expect(by_mode(steps, "focused").timeout_minutes).to eq(5)
    expect(steps.reject { |step| step.metadata["grader_mode"] == "focused" }).to all(have_attributes(timeout_minutes: 20))
  end

  it "can disable typecheck and enable coverage" do
    steps = described_class.grade_steps(
      config: { "typecheck" => false, "coverage" => true },
      default_failures: "strict"
    )

    full = by_mode(steps, "full")
    focused = by_mode(steps, "focused")
    ci = by_mode(steps, "ci")
    expect(full.run).not_to include("run_package_script typecheck")
    expect(full.metadata.dig("filter_capabilities", "typecheck")).to be(false)

    # Coverage instruments the review entry only -- it is the one phase whose
    # workflows run a coverage_analyze step. Landing and ci would pay for an
    # artifact nothing reads, and at landing that cost comes out of the
    # per-grader deadline a merge train has to clear.
    expect(focused.run).to include("--coverage")
    expect(focused.metadata["coverage_outputs"]).to eq([
      { "artifact" => "coverage/lcov.info", "format" => "lcov" }
    ])
    expect(focused.metadata.dig("filter_capabilities", "coverage")).to be(true)

    [ full, ci ].each do |step|
      expect(step.run).not_to include("--coverage")
      expect(step.metadata["coverage_outputs"]).to eq([])
      expect(step.metadata.dig("filter_capabilities", "coverage")).to be(false)
    end
  end

  it "declares the coverage artifact the Vite config actually writes" do
    steps = described_class.grade_steps(
      config: { "coverage" => true, "coverage_artifact" => "coverage/js/lcov.info" },
      default_failures: "strict"
    )
    focused = by_mode(steps, "focused")

    expect(focused.metadata["coverage_outputs"]).to eq([
      { "artifact" => "coverage/js/lcov.info", "format" => "lcov" }
    ])
  end

  it "rejects a coverage artifact that escapes the project" do
    [ "/etc/passwd", "../../coverage/lcov.info" ].each do |artifact|
      expect {
        described_class.grade_steps(config: { "coverage" => true, "coverage_artifact" => artifact }, default_failures: "strict")
      }.to raise_error(ArgumentError)
    end
  end

  it "leaves every entry uninstrumented when the repository has no review phase" do
    steps = described_class.grade_steps(
      config: { "coverage" => true, "phases" => %w[landing ci] },
      default_failures: "strict"
    ).reject { |step| step.phases.empty? }

    expect(steps.flat_map(&:phases)).to match_array(%w[landing ci])
    expect(steps.map(&:run)).to all(satisfy { |run| !run.include?("--coverage") })
    expect(steps.map { |step| step.metadata["coverage_outputs"] }).to all(be_empty)
  end

  it "does not trust a bare node_modules directory when package.json typecheck needs tsc" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package.json"), <<~JSON)
        { "scripts": { "typecheck": "tsc --noEmit" } }
      JSON
      FileUtils.mkdir_p(File.join(dir, "node_modules"))
      File.write(File.join(dir, "npm"), <<~SH)
        #!/bin/sh
        [ "$1" = install ] || exit 0
        mkdir -p node_modules/.bin
        printf '#!/bin/sh\\n' > node_modules/.bin/tsc
        chmod +x node_modules/.bin/tsc
        exit 0
      SH
      File.chmod(0o755, File.join(dir, "npm"))

      command = by_mode(described_class.grade_steps(config: {}, default_failures: "strict"), "ci").run
      stubs = 'npx() { echo "$1"; };'
      _stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{dir}:#{ENV.fetch("PATH")}" },
        "bash", "-c", "#{stubs} #{command}",
        chdir: dir
      )

      expect(status).to be_success, stderr
      expect(File).to be_executable(File.join(dir, "node_modules/.bin/tsc"))
    end
  end

  it "keeps package.json-only installs skipped when typecheck's tsc binary is already present" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package.json"), <<~JSON)
        { "scripts": { "typecheck": "tsc --noEmit" } }
      JSON
      FileUtils.mkdir_p(File.join(dir, "node_modules/.bin"))
      File.write(File.join(dir, "node_modules/.bin/tsc"), "#!/bin/sh\n")
      File.chmod(0o755, File.join(dir, "node_modules/.bin/tsc"))
      File.write(File.join(dir, "npm"), "#!/bin/sh\n[ \"$1\" = install ] || exit 0\necho unexpected > npm-calls.log\nexit 1\n")
      File.chmod(0o755, File.join(dir, "npm"))

      command = by_mode(described_class.grade_steps(config: {}, default_failures: "strict"), "ci").run
      stubs = 'npx() { echo "$1"; };'
      _stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{dir}:#{ENV.fetch("PATH")}" },
        "bash", "-c", "#{stubs} #{command}",
        chdir: dir
      )

      expect(status).to be_success, stderr
      expect(File).not_to exist(File.join(dir, "npm-calls.log"))
    end
  end

  it "embeds a focused-file selector script that survives shell parsing as valid Ruby" do
    focused_step = by_mode(described_class.grade_steps(config: {}, default_failures: "strict"), "focused")

    argv = Shellwords.split(focused_step.run)
    selector_script = argv[argv.index("-e") + 1]

    expect { RubyVM::InstructionSequence.compile(selector_script) }.not_to raise_error
  end
end
