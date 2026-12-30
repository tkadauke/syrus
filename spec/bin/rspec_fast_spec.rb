# frozen_string_literal: true

require "open3"
require "rexml/document"
require "tmpdir"
require "spec_helper"

RSpec.describe "bin/rspec-fast", :ci_only do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:script) { File.join(root, "bin/rspec-fast") }

  def write_stub(path, body)
    File.write(path, body)
    File.chmod(0o755, path)
  end

  it "prepares the test database before preparing and running the parallel suite" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      FileUtils.cp(script, File.join(bin_dir, "rspec-fast"))
      log_path = File.join(dir, "calls.log")

      write_stub(File.join(bin_dir, "rails"), <<~BASH)
        #!/usr/bin/env bash
        printf 'rails RAILS_ENV=%s args=%s\\n' "$RAILS_ENV" "$*" >> calls.log
      BASH

      write_stub(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        shift
        printf 'bundle-exec command=%s RUN_CI_ONLY_SPECS=%s args=%s\\n' "$1" "$RUN_CI_ONLY_SPECS" "$*" >> calls.log
      BASH

      stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{ENV.fetch("PATH")}", "HOME" => ENV.fetch("HOME"), "RSPEC_PROCESSES" => "8" },
        "bash",
        File.join(bin_dir, "rspec-fast"),
        "spec/models/job_spec.rb",
        chdir: dir,
        unsetenv_others: true
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(File.read(log_path).lines.map(&:chomp)).to eq([
        "rails RAILS_ENV=test args=db:test:prepare",
        "bundle-exec command=rake RUN_CI_ONLY_SPECS=false args=rake parallel:prepare",
        "bundle-exec command=parallel_rspec RUN_CI_ONLY_SPECS=false args=parallel_rspec -n 8 --quiet --runtime-log .syrus/parallel_runtime_rspec.log --exec-args bin/rspec-worker spec/models/job_spec.rb"
      ])
    end
  end

  # Each parallel worker writes its own JUnit document covering only its slice
  # of the suite, so ingesting one of them would silently record a fraction of
  # the run. bin/rspec-fast merges them into the single path the rspec grader
  # declares as `junit_output:`.
  it "merges per-worker JUnit documents into one testsuites file" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      FileUtils.cp(script, File.join(bin_dir, "rspec-fast"))

      write_stub(File.join(bin_dir, "rails"), "#!/usr/bin/env bash\nexit 0\n")
      # Stand in for parallel_rspec: emit two per-worker documents the way the
      # real workers would.
      write_stub(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        if [ "$2" = "parallel_rspec" ]; then
          mkdir -p "$RSPEC_JUNIT_DIR"
          printf '%s' "<testsuite name='rspec' tests='2' failures='1' errors='0' skipped='0' time='1.5'><testcase name='a'/><testcase name='b'/></testsuite>" > "$RSPEC_JUNIT_DIR/rspec-junit-1.xml"
          printf '%s' "<testsuite name='rspec' tests='3' failures='0' errors='0' skipped='1' time='2.5'><testcase name='c'/></testsuite>" > "$RSPEC_JUNIT_DIR/rspec-junit-2.xml"
        fi
        exit 0
      BASH

      _stdout, _stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{ENV.fetch("PATH")}", "HOME" => ENV.fetch("HOME") },
        "bash",
        File.join(bin_dir, "rspec-fast"),
        "spec/models/job_spec.rb",
        chdir: dir,
        unsetenv_others: true
      )

      expect(status).to be_success
      merged = File.read(File.join(dir, ".syrus/grade-output/rspec-junit.xml"))
      doc = REXML::Document.new(merged)

      expect(doc.root.name).to eq("testsuites")
      suites = doc.root.elements.to_a("testsuite")
      expect(suites.map { |suite| suite.attributes["tests"] }).to contain_exactly("2", "3")
      # Totals are summed across workers, not taken from whichever file was last.
      expect(doc.root.attributes["tests"]).to eq("5")
      expect(doc.root.attributes["failures"]).to eq("1")
      expect(doc.root.attributes["skipped"]).to eq("1")
      # JunitXmlParser reads a <testsuites> wrapper, which is why the merge
      # produces one; it is exercised against Rails in the parser's own spec.
      cases = suites.map { |suite| suite.elements.to_a("testcase").map { |test| test.attributes["name"] }.sort }
      expect(cases).to contain_exactly(%w[a b], %w[c])
    end
  end

  it "prints failed examples from worker JSON when the parallel output is quiet" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      FileUtils.cp(script, File.join(bin_dir, "rspec-fast"))

      write_stub(File.join(bin_dir, "rails"), "#!/usr/bin/env bash\nexit 0\n")
      write_stub(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        if [ "$2" = "parallel_rspec" ]; then
          mkdir -p "$RSPEC_JSON_DIR"
          cat > "$RSPEC_JSON_DIR/rspec-1.json" <<'JSON'
        {
          "summary": { "example_count": 2, "failure_count": 1, "pending_count": 0 },
          "examples": [
            {
              "id": "./spec/services/widget_spec.rb[1:1]",
              "status": "failed",
              "file_path": "./spec/services/widget_spec.rb",
              "line_number": 42,
              "full_description": "Widget does the important thing",
              "exception": { "message": "expected true, got false\\nsecond line" },
              "run_time": 0.12
            },
            {
              "status": "passed",
              "file_path": "./spec/services/other_spec.rb",
              "line_number": 7,
              "run_time": 0.01
            }
          ]
        }
        JSON
          exit 1
        fi
        exit 0
      BASH

      stdout, _stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{ENV.fetch("PATH")}", "HOME" => ENV.fetch("HOME") },
        "bash",
        File.join(bin_dir, "rspec-fast"),
        "spec/services/widget_spec.rb",
        chdir: dir,
        unsetenv_others: true
      )

      expect(status.exitstatus).to eq(1)
      expect(stdout).to include("2 examples, 1 failures")
      expect(stdout).to include("Failed examples:")
      expect(stdout).to include("rspec spec/services/widget_spec.rb:42 # Widget does the important thing")
      expect(stdout).to include("expected true, got false")
    end
  end

  # With no locale set Ruby reads files as US-ASCII, and the summary step
  # crashed on the first non-ASCII example description -- turning a green run
  # into a non-zero exit with no summary.
  it "summarizes worker JSON holding non-ASCII text when no locale is set" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      FileUtils.cp(script, File.join(bin_dir, "rspec-fast"))

      write_stub(File.join(bin_dir, "rails"), "#!/usr/bin/env bash\nexit 0\n")
      write_stub(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        if [ "$2" = "parallel_rspec" ]; then
          mkdir -p "$RSPEC_JSON_DIR"
          cat > "$RSPEC_JSON_DIR/rspec-1.json" <<'JSON'
        {
          "summary": { "example_count": 1, "failure_count": 0, "pending_count": 0 },
          "examples": [
            { "status": "passed", "file_path": "./spec/services/caf\u00e9_spec.rb", "full_description": "serves caf\u00e9 \u2014 hot", "run_time": 0.01 }
          ]
        }
        JSON
          printf '%s' '{"summary":{},"examples":[{"full_description":"\u2014 literal: —"}]}' > "$RSPEC_JSON_DIR/rspec-2.json"
        fi
        exit 0
      BASH

      stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{ENV.fetch("PATH")}", "HOME" => ENV.fetch("HOME") },
        "bash",
        File.join(bin_dir, "rspec-fast"),
        "spec/services/cafe_spec.rb",
        chdir: dir,
        unsetenv_others: true
      )

      expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stdout).to include("1 examples, 0 failures")
    end
  end

  it "forces RUN_CI_ONLY_SPECS=false even when the ambient environment sets CI=true" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      FileUtils.cp(script, File.join(bin_dir, "rspec-fast"))
      log_path = File.join(dir, "calls.log")

      write_stub(File.join(bin_dir, "rails"), <<~BASH)
        #!/usr/bin/env bash
        printf 'rails RAILS_ENV=%s args=%s\\n' "$RAILS_ENV" "$*" >> calls.log
      BASH

      write_stub(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        shift
        printf 'bundle-exec command=%s RUN_CI_ONLY_SPECS=%s\\n' "$1" "$RUN_CI_ONLY_SPECS" >> calls.log
      BASH

      # GitHub Actions sets CI=true on every job. The parallel main pass must
      # still exclude :ci_only specs (they run in bin/rspec-ci's dedicated
      # serial pass instead) or a schema-mutating migration spec can corrupt
      # a shared parallel worker process for every spec that runs after it.
      stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{ENV.fetch("PATH")}", "HOME" => ENV.fetch("HOME"), "CI" => "true" },
        "bash",
        File.join(bin_dir, "rspec-fast"),
        "spec/models/job_spec.rb",
        chdir: dir,
        unsetenv_others: true
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      bundle_lines = File.read(log_path).lines.map(&:chomp).grep(/^bundle-exec/)
      expect(bundle_lines).to all(match(/RUN_CI_ONLY_SPECS=false\z/))
    end
  end

  it "reuses an outer rspec-fast lock when one is already held by the caller" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      FileUtils.cp(script, File.join(bin_dir, "rspec-fast"))
      FileUtils.mkdir_p(File.join(dir, ".syrus"))
      log_path = File.join(dir, "calls.log")

      write_stub(File.join(bin_dir, "rails"), <<~BASH)
        #!/usr/bin/env bash
        printf 'rails args=%s\\n' "$*" >> calls.log
      BASH

      write_stub(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        shift
        printf 'bundle-exec command=%s args=%s\\n' "$1" "$*" >> calls.log
      BASH

      lock = File.open(File.join(dir, ".syrus/rspec-fast.lock"), "w")
      expect(lock.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy

      _stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{ENV.fetch("PATH")}", "HOME" => ENV.fetch("HOME"), "RSPEC_FAST_LOCK_HELD" => "1" },
        "bash",
        File.join(bin_dir, "rspec-fast"),
        "spec/models/job_spec.rb",
        chdir: dir,
        unsetenv_others: true
      )

      expect(status).to be_success, stderr
      expect(File.read(log_path)).to include("rails args=db:test:prepare")
    ensure
      lock&.close
    end
  end
end
