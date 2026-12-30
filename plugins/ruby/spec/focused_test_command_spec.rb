require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe Ruby::FocusedTestCommand do
  it "derives an exact-example isolated repro command" do
    command = described_class.isolated_command_for(
      grader_name: "rspec",
      grader_command: "bundle exec rspec",
      test_case: { "file_path" => "spec/foo_spec.rb", "suite_name" => "Foo", "name" => "does the thing" }
    )

    expect(command).to include("spec/foo_spec.rb --example does\\ the\\ thing")
  end

  # Run the shell with stand-ins for the external tools. A failed bundle
  # check exercises the install fallback before the Rails and RSpec runs.
  def expect_focused_run(command, file:, worker: false, ci: false, tag: ci ? "ci_only" : "~ci_only", number: nil)
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("bin").mkdir
      root.join("config").mkdir
      root.join("config/database.yml").write("")
      %w[bundle rails rspec-worker].each do |tool|
        path = root.join("bin", tool)
        path.write(<<~'SH')
          #!/bin/sh
          echo "${0##*/} $*"
          if [ "${0##*/}" != rails ]; then
            printf '%s\t%s\t%s\n' "${0##*/} $*" "$BUNDLE_PATH" "$BUNDLE_APP_CONFIG" >> bundler_paths
          fi
          if [ "$1" = check ]; then exit 1; fi
          echo "$RAILS_ENV $RUN_CI_ONLY_SPECS $COVERAGE $TEST_ENV_NUMBER" >> environments
        SH
        path.chmod(0o755)
      end
      env = { "PATH" => "#{root}/bin:#{ENV.fetch('PATH')}", "TEST_ENV_NUMBER" => number, "BUNDLE_INSTALL_JOBS" => nil,
              "BUNDLE_PATH" => nil, "BUNDLE_APP_CONFIG" => nil, "RAILS_ENV" => nil, "RUN_CI_ONLY_SPECS" => nil, "COVERAGE" => nil }
      stdout, stderr, status = Open3.capture3(env, "bash", "-c", command, chdir: dir)

      expect(status).to be_success, stderr
      runner = worker ? "rspec-worker" : "bundle exec rspec"
      expect(stdout.lines(chomp: true)).to eq([
        "bundle check", "bundle install --jobs 1", "rails db:test:prepare", "#{runner} --tag #{tag} #{file}"
      ])
      # The install fallback would mask a path error reported via bundle check's exit status.
      root.join("bundler_paths").each_line(chomp: true) do |line|
        invocation, bundle_path, app_config = line.split("\t", -1)
        expect(bundle_path).to eq(root.realpath.join("vendor/bundle").to_s), "Wrong BUNDLE_PATH for #{invocation}"
        expect(app_config).to eq(root.realpath.join(".bundle").to_s), "Wrong BUNDLE_APP_CONFIG for #{invocation}"
      end
      environment = root.join("environments").readlines(chomp: true).uniq.sole
      expect(environment).to match(/\Atest #{ci} false _syrus_flaky_\w+\z/) unless number
      expect(environment).to eq("test #{ci} false #{number}") if number
      environment.split.last
    end
  end

  it "provides a one-time Rails test database setup for focused RSpec repeats" do
    expect(described_class.prepare_command_for(grader_name: "rspec", grader_command: "bundle exec rspec")).to eq(
      "if [ -x bin/rails ] && [ -f config/database.yml ]; then RAILS_ENV=test bin/rails db:test:prepare; fi"
    )
  end

  it "synthesizes a focused RSpec command when the grader opts into plugin strategy" do
    command = described_class.command_for(
      grader_name: "rspec",
      grader_command: "bin/rspec",
      failed_cases: [
        { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget fails", "file_path" => "spec/models/widget_spec.rb" },
        { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget also fails", "file_path" => "spec/models/widget_spec.rb" }
      ],
      base_retry: { "strategy" => "plugin" }
    )

    expect_focused_run(command, file: "spec/models/widget_spec.rb")
  end

  it "isolates retries by grader and file while respecting an assigned database" do
    database = lambda do |grader, file, number = nil|
      command = described_class.command_for(
        grader_name: grader, grader_command: "bin/rspec", failed_cases: [ { "file_path" => file } ],
        base_retry: { "strategy" => "plugin" }
      )
      expect_focused_run(command, file:, number:)
    end

    original = database.call("rspec", "spec/a_spec.rb")
    expect(database.call("rspec", "spec/a_spec.rb")).to eq(original)
    expect(database.call("rspec-focused", "spec/a_spec.rb")).not_to eq(original)
    expect(database.call("rspec", "spec/b_spec.rb")).not_to eq(original)
    expect(database.call("rspec", "spec/a_spec.rb", "assigned")).to eq("assigned")
  end

  it "preserves ci_only inclusion for ci-only RSpec graders" do
    command = described_class.command_for(
      grader_name: "rspec-ci",
      grader_command: "RUN_CI_ONLY_SPECS=true bundle exec rspec",
      failed_cases: [ { "file_path" => "spec/migrations/widget_spec.rb", "name" => "Widget migrates" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect_focused_run(command, file: "spec/migrations/widget_spec.rb", ci: true)
  end

  it "preserves explicit RSpec tag filters from the grader command" do
    command = described_class.command_for(
      grader_name: "rspec-focused",
      grader_command: "bundle exec rspec --tag ~slow",
      failed_cases: [ { "file_path" => "spec/models/widget_spec.rb" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect_focused_run(command, file: "spec/models/widget_spec.rb", tag: "~slow")
  end

  it "preserves RSpec tag filters passed through RSPEC_TAG_ARGS" do
    command = described_class.command_for(
      grader_name: "rspec-focused",
      grader_command: "RSPEC_TAG_ARGS=--tag\\ \\~external bundle exec parallel_rspec --exec-args bin/rspec-worker",
      failed_cases: [ { "file_path" => "plugins/muse_agent/spec/services/muse_invocation_spec.rb" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect_focused_run(command, file: "plugins/muse_agent/spec/services/muse_invocation_spec.rb", worker: true, tag: "~external")
  end

  # Regression. The rspec-ci grader command holds two rspec invocations: the
  # parallel pass filtered with `--tag ~ci_only` and the serial ci-only pass
  # filtered with `--tag ci_only`. Scraping every `--tag` out of it produced
  # `--tag ~ci_only --tag ci_only`, which asks one rspec run for examples that
  # are ci_only and not ci_only at the same time. Nothing matches, so the
  # focused base-revision retry ran zero examples and reported
  # `base_retry_output_not_parseable` -- and with no base comparison the
  # grader could never apply `allow_inherited`, leaving main red indefinitely.
  it "falls back to the grader's own tag when the scraped filters contradict each other" do
    composite = 'bundle exec parallel_rspec -n 6 --exec-args bin/rspec-worker --tag ~ci_only && ' \
                'RUN_CI_ONLY_SPECS=true bundle exec rspec --tag ci_only'

    command = described_class.command_for(
      grader_name: "rspec-ci",
      grader_command: composite,
      failed_cases: [ { "file_path" => "spec/models/widget_spec.rb" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect(rspec_tags_in(command)).to eq([ "ci_only" ])
  end

  it "keeps several non-contradicting tag filters and drops duplicates" do
    command = described_class.command_for(
      grader_name: "rspec",
      grader_command: "bundle exec rspec --tag ~ci_only --tag ~work_engine_simulation_assertions --tag ~ci_only",
      failed_cases: [ { "file_path" => "spec/models/widget_spec.rb" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect(rspec_tags_in(command)).to eq([ "~ci_only", "~work_engine_simulation_assertions" ])
  end

  it "declines when the grader did not opt into plugin strategy" do
    command = described_class.command_for(
      grader_name: "rspec",
      grader_command: "bin/rspec",
      failed_cases: [ { "file_path" => "spec/models/widget_spec.rb", "name" => "Widget fails" } ],
      base_retry: { "strategy" => "files_as_args" }
    )

    expect(command).to be_nil
  end

  it "uses the grader's RSpec worker when the grader command runs through one" do
    command = described_class.command_for(
      grader_name: "rspec-focused",
      grader_command: "bundle exec parallel_rspec --exec-args bin/rspec-worker $(cat .syrus/rspec-focused-files)",
      failed_cases: [
        { "suite_name" => "spec/models/widget_spec.rb", "name" => "Widget fails", "file_path" => "spec/models/widget_spec.rb" }
      ],
      base_retry: { "strategy" => "plugin" }
    )

    expect_focused_run(command, file: "spec/models/widget_spec.rb", worker: true)
  end

  it "declines non-rspec graders" do
    command = described_class.command_for(
      grader_name: "react-tests",
      grader_command: "npx vitest run",
      failed_cases: [ { "file_path" => "app/frontend/App.test.tsx", "name" => "fails" } ],
      base_retry: { "strategy" => "plugin" }
    )

    expect(command).to be_nil
  end

  # Reads the tag filters back out of the generated shell command, so the
  # assertions do not depend on how Shellwords escaped `~`.
  def rspec_tags_in(command)
    Shellwords.split(command).each_cons(2).filter_map { |flag, value| value if flag == "--tag" }
  end
end
