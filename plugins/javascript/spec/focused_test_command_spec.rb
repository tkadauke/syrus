require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe JavaScript::FocusedTestCommand do
  it "derives an exact-test isolated repro command" do
    command = described_class.isolated_command_for(
      grader_name: "vitest",
      grader_command: "npx vitest run",
      test_case: { "file_path" => "src/foo.test.ts", "name" => "does the thing" }
    )

    expect(command).to include("src/foo.test.ts -t does\\ the\\ thing")
  end

  it "focuses JavaScript graders to failed test files" do
    command = described_class.command_for(
      grader_name: "react-tests",
      grader_command: "npx vitest run",
      failed_cases: [
        { "file_path" => "app/frontend/routes/App.test.tsx", "name" => "renders dashboard" },
        { "suite_name" => "plugins/demo/app/frontend/demo.spec.ts", "name" => "renders" }
      ],
      base_retry: { "strategy" => "plugin" }
    )

    expect(command).to include("npm ci")
    expect(command).to include("npx vitest run --maxWorkers=1")
    expect(command).to include("--reporter=junit")
    expect(command).to include("app/frontend/routes/App.test.tsx plugins/demo/app/frontend/demo.spec.ts")
  end

  it "uses lockfile-specific package managers and freshness markers" do
    command = described_class.command_for(
      grader_name: "react-tests",
      grader_command: "npx vitest run",
      failed_cases: [ { "file_path" => "app.test.tsx" } ],
      base_retry: { "strategy" => "plugin" }
    )

    {
      "yarn.lock" => [ ".yarn-integrity", "yarn install --frozen-lockfile" ],
      "pnpm-lock.yaml" => [ ".modules.yaml", "pnpm install --frozen-lockfile" ],
      "package-lock.json" => [ ".package-lock.json", "npm ci" ],
      "package.json" => [ ".package-lock.json", "npm install" ]
    }.each do |file, (marker, install)|
      Dir.mktmpdir do |dir|
        root = Pathname.new(dir)
        root.join("node_modules/.bin").mkpath
        root.join(file).write("{}")
        stubs = 'yarn() { echo "yarn $*"; }; pnpm() { echo "pnpm $*"; }; npm() { echo "npm $*"; }; npx() { echo "$1"; };'
        run = lambda do
          stdout, stderr, status = Open3.capture3("bash", "-c", "#{stubs} #{command}", chdir: dir)
          expect(status).to be_success, stderr
          stdout.lines.map(&:strip)
        end

        expect(run.call).to eq([ install, "vitest" ])
        root.join("node_modules", marker).write("")
        expect(run.call).to eq([ "vitest" ])
      end
    end
  end

  it "runs in the grader project directory with project-relative test paths" do
    command = described_class.command_for(
      grader_name: "website-tests",
      grader_command: "npx vitest run",
      failed_cases: [ { "file_path" => "website/src/app.test.tsx" } ],
      base_retry: { "strategy" => "plugin" },
      project_path: "website"
    )

    expect(command).to start_with("cd website &&")
    expect(command).to include("--outputFile.junit=../.syrus/grade-output/website-tests-junit.xml")
    expect(command).to end_with("src/app.test.tsx")
    expect(command).not_to include("website/src/app.test.tsx")
  end

  it "declines when the grader did not opt into plugin strategy" do
    command = described_class.command_for(
      grader_name: "react-tests",
      grader_command: "npx vitest run",
      failed_cases: [ { "file_path" => "app/frontend/routes/App.test.tsx", "name" => "renders dashboard" } ],
      base_retry: { "strategy" => "files_as_args" }
    )

    expect(command).to be_nil
  end

  it "declines non-JavaScript graders" do
    command = described_class.command_for(
      grader_name: "rspec",
      grader_command: "bundle exec rspec",
      failed_cases: [ { "file_path" => "spec/models/job_spec.rb", "name" => "works" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect(command).to be_nil
  end
end
