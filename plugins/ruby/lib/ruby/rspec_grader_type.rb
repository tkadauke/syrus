require "shellwords"
require "base64"

module Ruby
  class RspecGraderType
    include Syrus::Host::EcosystemGraderCoverage

    DEFAULT_TIMEOUT_MINUTES = 15
    DEFAULT_CHANGED_FILES = [
      "*.rb",
      "**/*.rb",
      "*.gemspec",
      "Gemfile",
      "Gemfile.lock",
      ".rspec",
      ".rspec-local"
    ].freeze
    DEFAULT_RSPEC_PATHS = [ "spec" ].freeze

    def self.type_name
      "rspec"
    end

    def self.grade_steps(config:, default_failures:)
      new(config: config, default_failures: default_failures).grade_steps
    end

    def initialize(config:, default_failures:)
      @config = config.to_h.stringify_keys
      @default_failures = default_failures
    end

    def grade_steps
      validate_excluded_spec_paths!
      validate_include_ci_tags!
      return fixed_full_path_grade_steps if fixed_full_path?

      landing_coverage = coverage_for_phases?(coverage?, landing_phases)
      review_coverage = coverage_for_phases?(coverage?, review_phases)
      ci_coverage = coverage_for_phases?(coverage?, ci_phases)

      [
        grade_step(name: full_name, run: full_command(coverage: landing_coverage), phases: landing_phases, mode: "full", junit_output: junit_output(full_name), when_files_changed: configured_scope, coverage: landing_coverage),
        grade_step(name: focused_name, run: focused_command(coverage: review_coverage), phases: review_phases, mode: "focused", junit_output: junit_output(focused_name), when_files_changed: focused_scope, coverage: review_coverage),
        *ci_grade_steps(ci_coverage)
      ]
    end

    private

    attr_reader :config, :default_failures

    # `parallel_rspec.shards: N` splits the CI grader into N graders that each
    # run a disjoint slice of the spec files. Every shard is its own
    # distributed grader Step, so they land on different workers and run at
    # the same time; the CI suite was the critical path of nearly every
    # grading pass, running for an hour on one worker while the others idled.
    def ci_grade_steps(coverage)
      count = ci_shard_count
      return [ grade_step(name: ci_name, run: ci_command(coverage: coverage), phases: ci_phases, mode: "ci", junit_output: junit_output(ci_name), when_files_changed: configured_scope, coverage: coverage) ] if count <= 1

      shards = (1..count).map do |index|
        grade_step(
          name: ci_shard_name(index, count),
          run: ci_command(coverage: false, shard: [ index, count ]),
          phases: ci_phases, mode: "ci", junit_output: junit_output(ci_name),
          when_files_changed: configured_scope, coverage: false,
          shard: { "index" => index, "count" => count }
        )
      end
      return shards unless serial_shard?

      # The serial paths otherwise ran after the last shard's parallel pass,
      # making that shard the long pole of every grading round (about twice
      # the others). As a grader of its own they run beside the shards.
      shards + [
        grade_step(
          name: "#{ci_name}-serial",
          run: ci_serial_command,
          phases: ci_phases, mode: "ci", junit_output: extra_junit_output(ci_name, "serial"),
          when_files_changed: configured_scope, coverage: false,
          # Without a suffix it read as the unsharded suite running beside
          # its own shards.
          label_suffix: "serial"
        )
      ]
    end

    def serial_shard?
      parallel_config["serial_shard"] == true
    end

    def ci_serial_command
      serial_rspec_command(
        junit_output: extra_junit_output(ci_name, "serial"),
        json_output: extra_json_output(ci_name, "serial"),
        coverage: false,
        env: { "RUN_CI_ONLY_SPECS" => "true" },
        args: [ *combined_ci_tag_args, *parallel_serial_paths ]
      )
    end

    def ci_shard_name(index, count)
      "#{ci_name}-#{index}-of-#{count}"
    end

    # Sharding rides on the combined CI pass (CI-tag examples in the parallel
    # pass, serial_paths afterwards), the only CI shape whose file set can be
    # split without changing which examples run.
    def ci_shard_count
      raw = parallel_config["shards"]
      return 1 if raw.blank?

      count = Integer(raw.to_s, 10)
      raise ArgumentError, "parallel_rspec.shards must be a positive integer" unless count.positive?
      return 1 if count == 1
      unless parallel_rspec_enabled_for?("ci") && tag_args_for("ci").any? && parallel_serial_paths.any? && tags_for("full", "include").empty? && parallel_exec_args.present?
        raise ArgumentError, "parallel_rspec.shards needs parallel CI mode with CI tags, serial_paths and exec_args"
      end

      count
    rescue TypeError
      raise ArgumentError, "parallel_rspec.shards must be a positive integer"
    end

    def fixed_full_path_grade_steps
      unless explicit_rspec_paths?
        raise ArgumentError, "fixed_full_path requires paths or spec_paths"
      end

      coverage = coverage_for_phases?(coverage?, configured_phases)

      [
        grade_step(
          name: full_name,
          run: full_command(coverage: coverage),
          phases: configured_phases,
          mode: "full",
          junit_output: junit_output(full_name),
          when_files_changed: configured_scope,
          coverage: coverage
        )
      ]
    end

    def fixed_full_path?
      ActiveModel::Type::Boolean.new.cast(config["fixed_full_path"])
    end

    def explicit_rspec_paths?
      config.key?("paths") || config.key?("spec_paths")
    end

    def full_name
      config["name"].to_s.strip.presence || "rspec"
    end

    def focused_name
      "#{full_name}-focused"
    end

    def ci_name
      "#{full_name}-ci"
    end

    def landing_phases
      configured_phases & %w[landing promotion]
    end

    def review_phases
      configured_phases & %w[review unland]
    end

    def ci_phases
      configured_phases.include?("ci") ? %w[ci] : []
    end

    def configured_phases
      raw = config["phases"]
      phases =
        case raw
        when nil then Syrus::Host::GraderDefaults.default_phases
        when String then [ raw ]
        else Array(raw)
        end
      phases.map(&:to_s).map(&:strip).reject(&:empty?)
    end

    def required?
      return true unless config.key?("required")

      ActiveModel::Type::Boolean.new.cast(config["required"])
    end

    def timeout_minutes(mode)
      raw = mode_timeout_minutes(mode)
      return DEFAULT_TIMEOUT_MINUTES if raw.blank?

      minutes = Integer(raw)
      raise ArgumentError, "timeout_minutes must be positive" unless minutes.positive?

      [ minutes, Syrus::Host::GraderDefaults.max_timeout_minutes ].min
    rescue ArgumentError
      raise ArgumentError, "timeout_minutes must be a positive integer"
    end

    def mode_timeout_minutes(mode)
      nested = config["timeouts"].is_a?(Hash) ? config["timeouts"].stringify_keys[mode] : nil
      config["#{mode}_timeout_minutes"].presence || nested.presence || config["timeout_minutes"]
    end

    def failures
      config["failures"].to_s.strip.presence || "allow_inherited"
    end

    def configured_scope
      patterns = Array(config["when_files_changed"]).map(&:to_s).map(&:strip).reject(&:empty?)
      patterns.presence || DEFAULT_CHANGED_FILES
    end

    def focused_scope
      configured_scope
    end

    def project_path
      config["_syrus_project_path"].to_s.strip.presence
    end

    def project_relative(path)
      path = path.to_s
      return path if project_path.blank? || path.start_with?("#{project_path}/")

      "#{project_path}/#{path}"
    end

    def configured_deps
      raw = config["deps"] || config["dependencies"]
      refs =
        case raw
        when nil then []
        when String then [ raw ]
        else Array(raw)
        end
      refs.map(&:to_s).map(&:strip).reject(&:empty?)
    end

    def description_for(mode)
      configured = config["description"].to_s.strip.presence
      return configured if configured

      case mode
      when "focused" then "Focused RSpec tests selected from changed Ruby files."
      when "ci" then "RSpec suite in CI mode, including CI-only examples when the repository uses that tag policy."
      else "RSpec suite."
      end
    end

    # Mode-aware operator-facing label ("RSpec", "RSpec (focused)", "RSpec
    # (CI)"); a project-label prefix (e.g. "rails plugin: ") is applied later
    # by TargetGraph::GradePlan once the owning project is known. An explicit
    # per-mode or blanket `display_name` config wins over the generated
    # default, mirroring `mode_timeout_minutes`.
    def display_name_for(mode)
      configured = mode_display_name(mode)
      return configured if configured

      case mode
      when "focused" then "RSpec (focused)"
      when "ci" then "RSpec (CI)"
      else "RSpec"
      end
    end

    def mode_display_name(mode)
      nested = config["display_names"].is_a?(Hash) ? config["display_names"].stringify_keys[mode] : nil
      config["#{mode}_display_name"].to_s.strip.presence || nested.to_s.strip.presence || config["display_name"].to_s.strip.presence
    end

    def base_retry
      Syrus::Host::GraderBaseRetry.new(strategy: "plugin", command: nil)
    end

    # A parallel rspec run scales with whatever cores it is granted, so it asks
    # for all of them and lets GraderResourceGrant decide; a serial run cannot
    # use more than one and must not claim more, or it would starve peers that
    # can. An explicit `resources:` in `.syrus.yml` wins either way, mirroring
    # the `display_name` precedence.
    #
    # `cpu_min: 2` records that parallelism below two processes buys nothing
    # beyond the serial path.
    #
    # Shards are different: they split one suite by recorded runtime, so the
    # round waits for whichever was granted the fewest cores.
    # `parallel_rspec.shard_cpu_min: N` makes N an admission input for the
    # shards only -- a host that cannot grant N reroutes the shard (for a
    # bounded wait) instead of running it narrow.
    def resource_request_for(mode, shard: nil)
      explicit = Syrus::Host::GraderResourceRequest.parse(config["resources"])
      return explicit if explicit
      return nil unless parallel_rspec_enabled_for?(mode)

      cpu_min = shard ? [ shard_cpu_min, 2 ].max : 2
      Syrus::Host::GraderResourceRequest.new(cpu: Syrus::Host::GraderResourceRequest::ALL, cpu_min: cpu_min)
    end

    def shard_cpu_min
      raw = parallel_config["shard_cpu_min"]
      return 2 if raw.blank?

      value = Integer(raw.to_s, 10)
      raise ArgumentError, "parallel_rspec.shard_cpu_min must be a positive integer" unless value.positive?

      value
    rescue TypeError
      raise ArgumentError, "parallel_rspec.shard_cpu_min must be a positive integer"
    end

    def coverage?
      ActiveModel::Type::Boolean.new.cast(config.fetch("coverage", false))
    end

    def junit_output(name)
      ".syrus/grade-output/#{artifact_name(name)}-junit.xml"
    end

    def json_output(name)
      ".syrus/rspec-json/#{artifact_name(name)}.json"
    end

    def artifact_name(name)
      return name if project_path.blank?

      "#{project_path.tr('/', '-')}-#{name}"
    end

    def full_command(coverage:)
      if include_ci_tags?
        return rspec_command(
          mode: "full",
          junit_output: junit_output(full_name),
          json_output: json_output(full_name),
          coverage: coverage,
          env: { "RUN_CI_ONLY_SPECS" => "true" },
          args: [ *combined_ci_tag_args, *rspec_paths ]
        )
      end

      rspec_command(
        mode: "full",
        junit_output: junit_output(full_name),
        json_output: json_output(full_name),
        coverage: coverage,
        args: [ *tag_args_for("full"), *rspec_paths ]
      )
    end

    # A fixed_full_path grader that runs files the CI suite leaves to it (see
    # exclude_paths) runs their CI-tag examples too, the way the combined CI
    # pass does: otherwise those examples ran nowhere once the suite stopped
    # running the files.
    def include_ci_tags?
      ActiveModel::Type::Boolean.new.cast(config["include_ci_tags"])
    end

    def validate_include_ci_tags!
      return unless include_ci_tags?
      raise ArgumentError, "include_ci_tags requires fixed_full_path" unless fixed_full_path?
      raise ArgumentError, "include_ci_tags requires tags.ci.include" if tags_for("ci", "include").empty?
    end

    def ci_command(coverage:, shard: nil)
      return combined_ci_command(coverage, shard: shard) if shard

      if parallel_rspec_enabled_for?("ci") && tag_args_for("ci").any? && (combined = combined_ci_command(coverage))
        return combined
      end

      if parallel_rspec_enabled_for?("ci") && tag_args_for("ci").any?
        return parallel_rspec_command(
          mode: "ci",
          junit_output: junit_output(ci_name),
          json_output: json_output(ci_name),
          coverage: coverage,
          env: { "RUN_CI_ONLY_SPECS" => "false" },
          args: [ *tag_args_for("full"), *rspec_paths ],
          extra_serial: {
            env: { "RUN_CI_ONLY_SPECS" => "true" },
            args: [ *tag_args_for("ci"), *rspec_paths ],
            json_output: extra_json_output(ci_name, "serial"),
            junit_output: extra_junit_output(ci_name, "serial")
          }
        )
      end

      rspec_command(
        mode: "ci",
        junit_output: junit_output(ci_name),
        json_output: json_output(ci_name),
        coverage: coverage,
        env: { "RUN_CI_ONLY_SPECS" => "true" },
        args: [ *tag_args_for("ci"), *rspec_paths ]
      )
    end

    # With `parallel_rspec.serial_paths`, the CI-tag examples join the parallel
    # pass instead of running in a serial pass of their own -- parallel_rspec
    # gives each worker its own database, so a CI-only example is no less
    # isolated there -- and only the listed paths (schema-changing migration
    # specs, subprocess-heavy scripts, non-transactional specs) stay serial.
    # The serial CI pass otherwise ran a quarter of the suite on one core and
    # was the longest part of the CI grader.
    def combined_ci_command(coverage, shard: nil)
      serial_paths = parallel_serial_paths
      return nil if serial_paths.empty?
      return nil if tags_for("full", "include").any?

      combined_tags = combined_ci_tag_args
      serial = {
        env: { "RUN_CI_ONLY_SPECS" => "true" },
        args: [ *combined_tags, *serial_paths ],
        json_output: extra_json_output(ci_name, "serial"),
        junit_output: extra_junit_output(ci_name, "serial")
      }
      return parallel_rspec_command(
        mode: "ci",
        junit_output: junit_output(ci_name),
        json_output: json_output(ci_name),
        coverage: coverage,
        env: { "RUN_CI_ONLY_SPECS" => "true" },
        args: [ *combined_tags, *rspec_paths ],
        exclude_paths: serial_paths,
        extra_serial: serial
      ) unless shard

      index, count = shard
      parallel_rspec_command(
        mode: "ci",
        junit_output: junit_output(ci_name),
        json_output: json_output(ci_name),
        coverage: false,
        env: { "RUN_CI_ONLY_SPECS" => "true" },
        args: [ *combined_tags, SHARD_FILES_EXPANSION ],
        shell_expand_args: true,
        exclude_paths: serial_paths,
        pre_command: shard_files_command(index, count, serial_paths + excluded_spec_paths),
        guard_empty_shard: true,
        # The serial paths run once: in a grader of their own with
        # `serial_shard`, otherwise in the last shard.
        extra_serial: index == count && !serial_shard? ? serial : nil
      )
    end

    SHARD_FILES_VARIABLE = "SYRUS_RSPEC_SHARD_FILES".freeze
    SHARD_FILES_EXPANSION = "$#{SHARD_FILES_VARIABLE}".freeze

    def shard_runtime_profile_path
      ".syrus/shard_runtime_#{artifact_name(ci_name)}.log"
    end

    # Every shard computes the same partition: spec files under the RSpec
    # paths (minus the serial paths), assigned longest-first to the lightest
    # shard. A file's weight is its recorded runtime from the suite-wide
    # profile when one was materialized (one snapshot per round, identical for
    # every shard). A file without history is estimated at the mean runtime of
    # the profiled files under its nearest directory that has any, or, with
    # none, by size at the profiled files' runtime per byte. Without a profile
    # the split is by file size alone.
    #
    # The estimate matters most for a long spec just split into parts: the
    # parts are small files with no history, and weighed by size they were
    # near-weightless, so the longest-first fill dealt them all to the same
    # lightest shard. Within the shard parallel_rspec's runtime grouping then
    # gave every file missing from its per-process log the same token runtime
    # and piled them onto one process again. So the shard also records its
    # files' weights in that log where it has none (a file new to the suite,
    # or one the partition moved here from another shard). Balancing by size left shards between six
    # and seventeen minutes apart, and the round waits for the slowest.
    def shard_files_command(index, count, excluded)
      script = Base64.strict_encode64(<<~'RUBY')
        index, count, profile, process_log = Integer(ARGV.shift), Integer(ARGV.shift), ARGV.shift, ARGV.shift
        paths, excluded = ARGV.join("\0").split("\0--\0", 2).map { |part| part.to_s.split("\0") }
        excluded = Array(excluded).map { |path| path.delete_prefix("./") }
        files = Array(paths).flat_map do |path|
          clean = path.delete_prefix("./")
          if File.directory?(clean) then Dir.glob(File.join(clean, "**", "*_spec.rb"))
          elsif clean.end_with?("_spec.rb") && File.file?(clean) then [ clean ]
          else []
          end
        end.uniq.reject { |file| excluded.any? { |prefix| file.start_with?(prefix) } }
        runtimes = {}
        if File.file?(profile)
          File.foreach(profile) do |line|
            path, _, seconds = line.strip.rpartition(":")
            value = Float(seconds, exception: false)
            runtimes[path.delete_prefix("./")] = value if !path.empty? && value && value.positive?
          end
        end
        profiled = files.select { |file| runtimes.key?(file) }
        profiled_bytes = profiled.sum { |file| File.size(file) }
        rate = profiled_bytes.positive? ? profiled.sum { |file| runtimes[file] } / profiled_bytes : nil
        directories = {}
        profiled.each do |file|
          directory = file
          until directory == File.dirname(directory)
            directory = File.dirname(directory)
            totals = (directories[directory] ||= [ 0.0, 0 ])
            totals[0] += runtimes[file]
            totals[1] += 1
          end
        end
        estimate = lambda do |file|
          directory = file
          until directory == File.dirname(directory)
            directory = File.dirname(directory)
            totals = directories[directory]
            return totals[0] / totals[1] if totals
          end
          rate ? File.size(file) * rate : File.size(file).to_f
        end
        weight = ->(file) { runtimes.fetch(file) { estimate.call(file) } }
        loads = Array.new(count, 0.0)
        buckets = Array.new(count) { [] }
        files.sort_by { |file| [ -weight.call(file), file ] }.each do |file|
          target = loads.each_with_index.min_by { |load, position| [ load, position ] }.last
          buckets[target] << file
          loads[target] += weight.call(file)
        end
        shard = buckets.fetch(index - 1).sort
        if !process_log.empty? && File.file?(process_log) && runtimes.any?
          logged = File.foreach(process_log).map { |line| line.strip.rpartition(":").first.delete_prefix("./") }.to_set
          missing = shard.reject { |file| logged.include?(file) }
          File.open(process_log, "a") { |log| missing.each { |file| log.puts("#{file}:#{weight.call(file).round(3)}") } } if missing.any?
        end
        puts shard.join(" ")
      RUBY
      process_log = parallel_runtime_grouping? ? parallel_runtime_log("ci") : ""
      args = Shellwords.join([ index.to_s, count.to_s, shard_runtime_profile_path, process_log, *rspec_paths, "--", *excluded ])
      <<~BASH.squish
        #{SHARD_FILES_VARIABLE}="$(ruby -rbase64 -rset -e 'eval(Base64.strict_decode64(ARGV.shift))' #{script} #{args})" ||
        { echo "[rspec] could not compute shard #{index}/#{count}'s spec files"; exit 1; };
        echo "[rspec] shard #{index}/#{count}: $(echo $#{SHARD_FILES_VARIABLE} | wc -w | tr -d ' ') spec file(s)";
      BASH
    end

    # Everything the full pass runs plus the CI-tag examples: the full mode's
    # exclusions minus the tags the CI mode includes. An empty tag list would
    # make a worker fall back to its own default exclusions (which drop the
    # CI-only examples), so an exclusion of a tag nothing carries stands in.
    COMBINED_PASS_NOOP_TAG = "syrus_no_such_tag"

    def combined_ci_tag_args
      excluded = tags_for("full", "exclude") - tags_for("ci", "include")
      excluded = [ COMBINED_PASS_NOOP_TAG ] if excluded.empty?
      excluded.flat_map { |tag| [ "--tag", "~#{tag}" ] }
    end

    def parallel_serial_paths
      Array(parallel_config["serial_paths"]).map(&:to_s).map(&:strip).reject(&:empty?).map { |path| project_relative(path) }
    end

    def rspec_paths
      raw = config["paths"] || config["spec_paths"] || DEFAULT_RSPEC_PATHS
      Array(raw).map(&:to_s).map(&:strip).reject(&:empty?).map { |path| project_relative(path) }
    end

    # Specs that guard repository-wide invariants -- architecture rules,
    # documentation audiences, i18n debt -- fail on changes that no
    # changed-file selection maps to them. Left to the CI suite, they surfaced
    # first on merge trains, where each miss cost a failed grading round and a
    # landing-fix agent while the landing slot was held.
    def focused_always_include
      Array(config["focused_always_include"]).map(&:to_s).map(&:strip).reject(&:empty?).map { |path| project_relative(path) }
    end

    # Spec paths the focused review run never executes, because another
    # grader in the same round already runs them under a budget sized for
    # them. parallel_rspec splits work by file, so one indivisible spec file
    # that takes longer than the focused budget times the focused grader out
    # on every attempt -- and a timeout is retried unchanged as an
    # infrastructure failure -- while the dedicated grader passes the very
    # same file. The full RSpec graders still run these before landing.
    def focused_exclude
      Array(config["focused_exclude"]).map(&:to_s).map(&:strip).reject(&:empty?).map { |path| project_relative(path) }
    end

    # Spec paths this grader never runs, in any mode, because another grader
    # of the same rounds runs them: `exclude_paths`. The repository-wide
    # consistency specs have a grader of their own that runs them once and
    # fails its round fast; the suite leaves them to it, so the shards, the
    # unsharded passes and the focused selection all skip them. A directory
    # ends in "/", a file in "_spec.rb"; any other entry names a directory.
    def excluded_spec_paths
      Array(config["exclude_paths"]).map(&:to_s).map(&:strip).reject(&:empty?).map do |path|
        relative = project_relative(path).delete_prefix("./")
        relative.end_with?("/", "_spec.rb") ? relative : "#{relative}/"
      end
    end

    # The suite's other path lists must not overlap what it leaves to another
    # grader: an explicit serial path still runs, and an always-included one
    # would be run here as well. A path the suite is configured to run may
    # contain an excluded one -- `spec` contains every one of them -- but not
    # lie inside one: RSpec runs a file named on its command line whatever it
    # excludes.
    def validate_excluded_spec_paths!
      excluded = excluded_spec_paths
      return if excluded.empty?

      unsafe = excluded.grep(/[,*?\[\]{}]/)
      raise ArgumentError, "exclude_paths must name plain paths, not patterns: #{unsafe.join(', ')}" if unsafe.any?

      { "parallel_rspec.serial_paths" => parallel_serial_paths, "focused_always_include" => focused_always_include }.each do |key, paths|
        overlap = paths.select { |path| excluded.any? { |owned| spec_path_within?(path, owned) || spec_path_within?(owned, path) } }
        raise ArgumentError, "exclude_paths overlaps #{key}: #{overlap.join(', ')}" if overlap.any?
      end

      inside = rspec_paths.select { |path| excluded.any? { |owned| spec_path_within?(path, owned) } }
      raise ArgumentError, "exclude_paths covers the paths this grader runs: #{inside.join(', ')}" if inside.any?
    end

    def spec_path_within?(path, prefix)
      path = path.delete_prefix("./")
      prefix = prefix.delete_prefix("./")
      return path.start_with?(prefix) if prefix.end_with?("/")

      path == prefix || path.start_with?("#{prefix}/")
    end

    def focused_always_include_snippet
      return ":;" if focused_always_include.empty?

      appends = focused_always_include.map do |path|
        escaped = Shellwords.escape(path)
        "if [ -e #{escaped} ]; then echo #{escaped} >> .syrus/rspec-focused-files; fi;"
      end
      "#{appends.join(' ')} sort -u -o .syrus/rspec-focused-files .syrus/rspec-focused-files;"
    end

    def focused_command(coverage:)
      fallback_command = rspec_command(
        mode: "focused",
        junit_output: junit_output(focused_name),
        json_output: json_output(focused_name),
        coverage: coverage,
        args: [ *tag_args_for("focused"), *rspec_paths ],
        skip_setup: true
      )
      focused_rspec_command = rspec_command(
        mode: "focused",
        junit_output: junit_output(focused_name),
        json_output: json_output(focused_name),
        coverage: coverage,
        args: [ *tag_args_for("focused"), "$(cat .syrus/rspec-focused-files)" ],
        shell_expand_args: true,
        skip_setup: true
      )
      <<~BASH
        #{setup_prefix} &&
        ruby -e #{Shellwords.escape(focused_selector_ruby)} > .syrus/rspec-focused-files &&
        if grep -qx '__SYRUS_NO_SCOPED_RUBY_CHANGES__' .syrus/rspec-focused-files; then
          echo "No changed Ruby files matched this RSpec grader's scope; skipping";
          : > .syrus/rspec-focused-files;
        elif grep -qx '__SYRUS_NO_FOCUSED_SPECS__' .syrus/rspec-focused-files; then
          : > .syrus/rspec-focused-files;
          #{focused_always_include_snippet}
          if [ -s .syrus/rspec-focused-files ]; then
            echo "No RSpec files cover the changed Ruby files; running only the always-included specs";
            #{focused_rspec_command}
          else
            echo "No RSpec files cover the changed Ruby files; skipping the focused run (the full RSpec graders cover it before landing)";
          fi
        elif [ ! -s .syrus/rspec-focused-files ]; then
          echo "No focused RSpec files matched changed Ruby files; falling back to full RSpec suite";
          #{fallback_command}
        else
          #{focused_always_include_snippet}
          #{focused_rspec_command}
        fi
      BASH
    end

    def rspec_command(mode:, junit_output:, json_output:, coverage:, env: {}, args: [], shell_expand_args: false, skip_setup: false)
      if parallel_rspec_enabled_for?(mode)
        return parallel_rspec_command(
          mode: mode,
          junit_output: junit_output,
          json_output: json_output,
          coverage: coverage,
          env: env,
          args: args,
          shell_expand_args: shell_expand_args,
          skip_setup: skip_setup
        )
      end

      serial_rspec_command(
        junit_output: junit_output,
        json_output: json_output,
        coverage: coverage,
        env: env,
        args: args,
        shell_expand_args: shell_expand_args,
        skip_setup: skip_setup
      )
    end

    def serial_rspec_command(junit_output:, json_output:, coverage:, env: {}, args: [], shell_expand_args: false, skip_setup: false)
      env = {
        "RAILS_ENV" => "${RAILS_ENV:-test}",
        "COVERAGE" => coverage ? "true" : "false"
      }.merge(env)

      env_prefix = env.map { |key, value| "#{key}=#{value}" }.join(" ")
      static_args = shell_expand_args ? args.join(" ") : Shellwords.join(args)
      junit_dir = Shellwords.escape(File.dirname(junit_output))
      json_dir = Shellwords.escape(File.dirname(json_output))
      junit = Shellwords.escape(junit_output)
      json = Shellwords.escape(json_output)
      command = <<~BASH.squish
        mkdir -p #{junit_dir} #{json_dir} &&
        rm -f #{junit} #{json} &&
        #{database_prepare_command}
        if bundle exec ruby -e 'gem "rspec_junit_formatter"' >/dev/null 2>&1; then
          #{env_prefix} bundle exec rspec --format progress --format json --out #{json} --format RspecJunitFormatter --out #{junit} #{serial_exclude_args} #{static_args};
        else
          #{env_prefix} bundle exec rspec --format progress --format json --out #{json} #{serial_exclude_args} #{static_args};
        fi
      BASH
      skip_setup ? command : "#{setup_prefix} && #{command}"
    end

    def parallel_rspec_command(mode:, junit_output:, json_output:, coverage:, env: {}, args: [], shell_expand_args: false, skip_setup: false, extra_serial: nil, exclude_paths: [], pre_command: nil, guard_empty_shard: false)
      raise ArgumentError, "parallel_rspec cannot use shell-expanded args without exec_args" if shell_expand_args && parallel_exec_args.blank?

      env = {
        "RAILS_ENV" => "${RAILS_ENV:-test}",
        "COVERAGE" => coverage ? "true" : "false",
        "RSPEC_JSON_DIR" => File.dirname(json_output),
        "RSPEC_JUNIT_DIR" => parallel_junit_dir(junit_output),
        "RSPEC_JUNIT_OUTPUT" => junit_output,
        "RSPEC_OUTPUT_PREFIX" => artifact_name(name_for_mode(mode)),
        "RSPEC_JUNIT_PREFIX" => "#{artifact_name(name_for_mode(mode))}-junit",
        "RSPEC_TAG_ARGS" => tag_args_for_env(args)
      }.merge(env)
      env_prefix = env.map { |key, value| "#{key}=#{Shellwords.escape(value.to_s)}" }.join(" ")
      junit_dir = Shellwords.escape(File.dirname(junit_output))
      json_dir = Shellwords.escape(File.dirname(json_output))
      shard_junit_dir = Shellwords.escape(parallel_junit_dir(junit_output))
      junit = Shellwords.escape(junit_output)
      json = Shellwords.escape(json_output)
      output_prefix = Shellwords.escape(artifact_name(name_for_mode(mode)))
      junit_prefix = Shellwords.escape("#{artifact_name(name_for_mode(mode))}-junit")
      parallel_args = [
        *parallel_process_args,
        "--quiet",
        *parallel_static_group_args,
        *parallel_exclude_args(exclude_paths),
        *parallel_execution_args(mode, args, json_output: json_output, junit_output: junit_output, shell_expand_args: shell_expand_args)
      ]
      parallel_command = parallel_shell_command(parallel_args, shell_expand_args: shell_expand_args)
      runtime_grouping_setup = parallel_runtime_grouping_setup(mode)
      extra_serial_command = extra_serial ? serial_extra_command(extra_serial) : nil
      status_checks = if extra_serial
        <<~BASH.squish
          if [ "$parallel_status" -ne 0 ]; then exit "$parallel_status"; fi;
          exit "$serial_status"
        BASH
      else
        %(exit "$parallel_status")
      end

      command = <<~BASH.squish
        #{previous_failure_gate(mode, junit_output: junit_output)}
        mkdir -p #{junit_dir} #{json_dir} #{shard_junit_dir} &&
        rm -f #{junit} #{json} #{shard_junit_dir}/#{junit_prefix}-*.xml #{json_dir}/#{output_prefix}-*.json &&
        #{parallel_process_setup}
        #{database_prepare_command}
        #{parallel_prepare_command}
        #{runtime_grouping_setup}
        #{pre_command}
        set +e;
        #{guarded_parallel_command("#{env_prefix} #{parallel_command}", guard_empty_shard)}
        #{extra_serial_command}
        set -e;
        #{merge_junit_command(shard_junit_dir, junit)} || true;
        #{status_checks}
      BASH
      skip_setup ? command : "#{setup_prefix} && #{command}"
    end

    # An empty shard must not hand parallel_rspec an empty file list: with no
    # paths it falls back to the whole default spec directory.
    def guarded_parallel_command(command, guard_empty_shard)
      return %(#{command}; parallel_status="$?";) unless guard_empty_shard

      %(if [ -n "$#{SHARD_FILES_VARIABLE}" ]; then #{command}; parallel_status="$?"; else echo "[rspec] shard has no spec files"; parallel_status=0; fi;)
    end

    def parallel_execution_args(mode, args, json_output:, junit_output:, shell_expand_args:)
      if parallel_exec_args.present?
        return [ "--exec-args", parallel_exec_args, *(shell_expand_args ? [ args.last.to_s ] : rspec_paths) ]
      end

      static_args = shell_expand_args ? leading_tag_args(args).join(" ") : Shellwords.join(leading_tag_args(args))
      test_paths = test_path_args(args)
      [
        "--test-options",
        [
          "--format progress",
          "--format json",
          "--out #{Shellwords.escape(parallel_json_output_pattern(json_output, name_for_mode(mode)))}",
          "--format RspecJunitFormatter",
          "--out #{Shellwords.escape(parallel_junit_output_pattern(junit_output, name_for_mode(mode)))}",
          static_args
        ].reject(&:blank?).join(" "),
        *(shell_expand_args ? [] : test_paths.presence || rspec_paths)
      ]
    end

    def parallel_shell_command(parallel_args, shell_expand_args:)
      runtime_prefix = parallel_runtime_grouping? ? "$parallel_runtime_args " : ""

      unless shell_expand_args && parallel_exec_args.present?
        rendered = Shellwords.join(parallel_args).gsub(PARALLEL_PROCESS_PLACEHOLDER) { '"$RSPEC_PARALLEL_PROCESSES"' }
        return "#{parallel_rspec_binary} #{runtime_prefix}#{rendered}"
      end

      expandable = parallel_args.last
      quoted = Shellwords.join(parallel_args[0...-1])
      rendered = quoted.gsub(PARALLEL_PROCESS_PLACEHOLDER) { '"$RSPEC_PARALLEL_PROCESSES"' }
      "#{parallel_rspec_binary} #{runtime_prefix}#{rendered} #{expandable}"
    end

    def serial_extra_command(extra_serial)
      serial = serial_rspec_command(
        junit_output: extra_serial.fetch(:junit_output),
        json_output: extra_serial.fetch(:json_output),
        coverage: false,
        env: extra_serial.fetch(:env, {}),
        args: extra_serial.fetch(:args),
        skip_setup: true
      )
      "set +e; #{serial}; serial_status=\"$?\";"
    end

    # Merging shard JUnit must never decide the grader's verdict. It runs after
    # `set -e`, so a failure here -- REXML choking on a truncated shard file, a
    # missing directory -- aborted the whole command before `status_checks`,
    # and the grader reported the merge error instead of the test outcome with
    # no evidence attached. A production repair loop lost its failing-test list
    # that way and fell back to naming the grader's own shell command, which
    # left the next repair iteration with nothing to act on. Hence `|| true`
    # at the call site: a failed merge costs evidence, never the result.
    def merge_junit_command(shard_junit_dir, junit)
      encoded_script = Base64.strict_encode64(<<~'RUBY')
        dir, out = ARGV
        files = Dir[File.join(dir, "*.xml")].sort
        exit if files.empty?
        merged = REXML::Document.new("<testsuites/>")
        totals = Hash.new(0)
        files.each do |path|
          doc = begin
            REXML::Document.new(File.read(path))
          rescue StandardError
            next
          end
          next unless doc.root
          suites = doc.root.name == "testsuites" ? doc.root.elements.to_a("testsuite") : [ doc.root ]
          suites.each do |suite|
            %w[tests failures errors skipped].each { |k| totals[k] += suite.attributes[k].to_i }
            totals["time"] += suite.attributes["time"].to_f
            merged.root.add_element(suite.deep_clone)
          end
        end
        exit if merged.root.elements.empty?
        %w[tests failures errors skipped].each { |k| merged.root.add_attribute(k, totals[k].to_s) }
        merged.root.add_attribute("time", format("%.6f", totals["time"]))
        File.write(out, merged.to_s)
      RUBY

      "ruby -rbase64 -rrexml/document -e 'eval(Base64.strict_decode64(ARGV.shift))' #{encoded_script} #{shard_junit_dir} #{junit}"
    end

    def database_prepare_command
      return "" unless database_prepare?

      %(if [ -x bin/rails ] && [ -f config/database.yml ]; then RAILS_ENV=test bin/rails db:test:prepare; fi &&)
    end

    def database_prepare?
      value = config.fetch("database_prepare", "auto")
      return true if value.to_s == "auto"

      ActiveModel::Type::Boolean.new.cast(value)
    end

    # Fail-fast gate for repair loops. Steps::Grader exports
    # SYRUS_PREVIOUS_FAILED_SPECS with the spec files this grader failed on the
    # previous iteration; run just those first and exit immediately if they are
    # still red. A repair that did not work is then rejected in seconds rather
    # than after a full suite -- ~38 minutes on this repository, paid three
    # times by a single production train.
    #
    # Passing the gate proves nothing, so it never short-circuits to success:
    # the full command still runs behind it and still decides the verdict. The
    # gate is skipped entirely when the variable is empty, which is every
    # first iteration and any grader with no recorded failures.
    # The gate writes JUnit to the grader's own junit_output as well as its
    # JSON. A round that stops at the gate otherwise leaves no test results:
    # every repair round after the first had no failed-test evidence, and a
    # merge train could never show its failures were inherited from main.
    def previous_failure_gate(mode, junit_output:)
      junit = Shellwords.escape(junit_output)
      junit_dir = Shellwords.escape(File.dirname(junit_output))
      ci_mode = mode.to_s == "ci" || (mode.to_s == "full" && include_ci_tags?)
      gate_env = ci_mode ? "RUN_CI_ONLY_SPECS=true " : "RUN_CI_ONLY_SPECS=false "
      # A CI grader has two passes: the parallel pass excludes ci_only and the
      # serial pass includes it. Previous failures can therefore come from
      # either pass, so a focused file gate must not filter to only one tag.
      gate_tags = ci_mode ? "" : Shellwords.join(tag_args_for(mode))
      <<~BASH.squish
        if [ -n "${SYRUS_PREVIOUS_FAILED_SPECS:-}" ]; then
          echo "[rspec] gate: re-running $(echo $SYRUS_PREVIOUS_FAILED_SPECS | wc -w) previously failing file(s) before the full suite";
          gate_json=".syrus/rspec-json/previous-failures-gate.json";
          mkdir -p "$(dirname "$gate_json")" #{junit_dir};
          rm -f "$gate_json" #{junit};
          if ! #{gate_env}bundle exec rspec #{gate_tags} --require rspec_junit_formatter --format progress --format json --out "$gate_json" --format RspecJunitFormatter --out #{junit} $SYRUS_PREVIOUS_FAILED_SPECS; then
            echo "[rspec] gate: previously failing examples still fail; skipping the full suite";
            exit 1;
          fi;
          if ! ruby -rjson -e 'result = JSON.parse(File.read(ARGV.fetch(0))); exit(result.dig("summary", "example_count").to_i.positive? ? 0 : 1)' "$gate_json"; then
            echo "[rspec] gate: no examples ran for the supplied files; refusing a vacuous pass";
            exit 1;
          fi;
          echo "[rspec] gate: passed, running the full suite";
        fi;
      BASH
    end

    def setup_prefix
      %(export BUNDLE_PATH="$PWD/vendor/bundle" BUNDLE_APP_CONFIG="$PWD/.bundle"; bundle check || bundle install --jobs "${BUNDLE_INSTALL_JOBS:-1}")
    end

    def parallel_prepare_command
      command = parallel_config["prepare_command"].to_s.strip
      command.present? ? %(PARALLEL_TEST_PROCESSORS="$RSPEC_PARALLEL_PROCESSES" #{command} &&) : ""
    end

    def parallel_rspec_enabled_for?(mode)
      raw = config["parallel_rspec"]
      return false if raw.blank?

      return true if raw == true

      if raw.is_a?(Hash)
        enabled = raw.key?("enabled") ? ActiveModel::Type::Boolean.new.cast(raw["enabled"]) : true
        return false unless enabled

        modes = Array(raw["rspec_modes"] || raw["generated_modes"] || raw["modes"] || raw["mode"]).map(&:to_s).map(&:strip).reject(&:empty?)
        return true if modes.empty?

        modes.include?(mode.to_s)
      else
        ActiveModel::Type::Boolean.new.cast(raw)
      end
    end

    def parallel_config
      config["parallel_rspec"].is_a?(Hash) ? config["parallel_rspec"].stringify_keys : {}
    end

    def parallel_rspec_binary
      parallel_config["command"].to_s.strip.presence || "bundle exec parallel_rspec"
    end

    def parallel_exec_args
      parallel_config["exec_args"].to_s.strip.presence
    end

    def parallel_process_args
      [ "-n", PARALLEL_PROCESS_PLACEHOLDER ]
    end

    PARALLEL_PROCESS_PLACEHOLDER = "__SYRUS_RSPEC_PROCESSES__"

    # parallel_rspec matches --exclude-pattern against each spec file path it
    # finds under a directory argument, and keeps only the last pattern given,
    # so the serial paths and the paths left to another grader share one.
    def parallel_exclude_args(paths)
      alternatives = paths.map { |path| Regexp.escape(path.delete_prefix("./")) } +
        excluded_spec_paths.map { |path| path.end_with?("/") ? Regexp.escape(path) : "#{Regexp.escape(path)}\\z" }
      return [] if alternatives.empty?

      [ "--exclude-pattern", "\\A(?:\\./)?(?:#{alternatives.uniq.join("|")})" ]
    end

    # RSpec's own --exclude-pattern, for a serial run: a glob it subtracts
    # from the files it finds under each directory argument. Absolute, because
    # RSpec joins a pattern that does not start with the directory it is
    # searching onto that directory, and a pattern list is judged by its first
    # entry. RSpec compares expanded paths, so the prefix is the physical
    # working directory, as Ruby sees it, rather than a symlinked $PWD.
    def serial_exclude_args
      return "" if excluded_spec_paths.empty?

      globs = excluded_spec_paths.map do |path|
        quoted = path.gsub(/["\\`$]/) { |character| "\\#{character}" }
        "$(pwd -P)/#{quoted}#{'**/*_spec.rb' if path.end_with?('/')}"
      end
      %(--exclude-pattern "#{globs.join(',')}")
    end

    def parallel_static_group_args
      group_by = parallel_config["group_by"].to_s.strip.presence
      return [] if group_by == "runtime"

      group_by ? [ "--group-by", group_by ] : []
    end

    def parallel_runtime_tolerance_args
      [
        *parallel_numeric_arg("allowed_missing", "--allowed-missing"),
        *parallel_numeric_arg("unknown_runtime", "--unknown-runtime")
      ]
    end

    def parallel_numeric_arg(config_key, option)
      value = parallel_config[config_key].to_s.strip.presence
      value ? [ option, value ] : []
    end

    # The resolved process count is echoed because its provenance was not
    # recoverable after the fact. A grant of 5 was logged by the grader while
    # the run produced ~21 shards, and nothing in the output said which number
    # reached `-n` or where it came from -- so whether the grant failed to
    # arrive, or arrived and was overridden, could not be told apart from the
    # logs. Oversubscribing a CPU-capped pod is the single most expensive thing
    # this command can do (Rails boot alone degraded from 3.4s to 38s per shard
    # under contention), so the number and its source are worth one line.
    def parallel_process_setup
      configured = parallel_config["processes"].to_s.strip.presence
      fallback = configured || '$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 1)'
      commands = [
        # Steps::Grader#resource_grant_env sets SYRUS_PROCESS_PARALLELISM and
        # logs the grant it came from, yet every production run so far reports
        # `source: host-cpu-fallback` and an `-n` equal to the raw host CPU
        # count -- so the value is not arriving. Distinguish unset from empty
        # here: nothing else in the chain can tell those apart after the fact,
        # and the difference points at different culprits.
        'echo "[rspec] SYRUS_PROCESS_PARALLELISM=[${SYRUS_PROCESS_PARALLELISM-<unset>}]"',
        'RSPEC_PARALLEL_PROCESSES="${SYRUS_PROCESS_PARALLELISM:-}"',
        'RSPEC_PARALLEL_SOURCE="SYRUS_PROCESS_PARALLELISM"',
        "if [ -z \"$RSPEC_PARALLEL_PROCESSES\" ]; then RSPEC_PARALLEL_PROCESSES=#{fallback}; RSPEC_PARALLEL_SOURCE=#{configured ? 'parallel_rspec.processes' : 'host-cpu-fallback'}; fi"
      ]
      if configured
        commands << "if [ \"$RSPEC_PARALLEL_PROCESSES\" -gt #{configured} ]; then RSPEC_PARALLEL_PROCESSES=#{configured}; RSPEC_PARALLEL_SOURCE=parallel_rspec.processes-cap; fi"
      end
      commands << 'if [ "$RSPEC_PARALLEL_PROCESSES" -lt 1 ]; then RSPEC_PARALLEL_PROCESSES=1; RSPEC_PARALLEL_SOURCE=floor; fi'
      commands << 'echo "[rspec] parallelism: -n $RSPEC_PARALLEL_PROCESSES (source: $RSPEC_PARALLEL_SOURCE; host cpus $(getconf _NPROCESSORS_ONLN 2>/dev/null || echo unknown))"'
      "#{commands.join('; ')};"
    end

    def parallel_runtime_log(mode)
      parallel_config["runtime_log"].to_s.strip.presence || ".syrus/parallel_runtime_#{artifact_name(name_for_mode(mode))}.log"
    end

    def parallel_runtime_grouping?
      parallel_config["group_by"].to_s.strip == "runtime"
    end

    def parallel_runtime_grouping_setup(mode)
      return "" unless parallel_runtime_grouping?

      runtime_log = parallel_runtime_log(mode)
      runtime_args = Shellwords.join([ "--group-by", "runtime", *parallel_runtime_tolerance_args, "--runtime-log", runtime_log ])
      escaped_runtime_log = Shellwords.escape(runtime_log)
      # Without a runtime profile, parallel_tests' default grouping balances by
      # *file count*, which on this suite produced shards of 3m53s to 9m56s --
      # the slowest one sets the grader's wall clock, so a 2.5x spread is paid
      # in full. `--group-by filesize` is a far better runtime proxy and needs
      # no recorded state, so it is the fallback rather than the default.
      fallback_args = Shellwords.join([ "--group-by", "filesize" ])
      <<~BASH.squish
        parallel_runtime_args="";
        if [ -s #{escaped_runtime_log} ]; then
          parallel_runtime_args=#{Shellwords.escape(runtime_args)};
        else
          parallel_runtime_args=#{Shellwords.escape(fallback_args)};
          echo "No RSpec runtime profile found at #{escaped_runtime_log}; grouping shards by file size";
        fi;
      BASH
    end

    def parallel_junit_dir(junit_output)
      configured = parallel_config["junit_dir"].to_s.strip.presence
      return configured if configured

      File.join(File.dirname(junit_output), "parallel-#{File.basename(junit_output, ".*")}")
    end

    def parallel_json_output_pattern(json_output, name)
      "#{File.dirname(json_output)}/#{artifact_name(name)}-${TEST_ENV_NUMBER:-1}.json"
    end

    def parallel_junit_output_pattern(junit_output, name)
      "#{parallel_junit_dir(junit_output)}/#{artifact_name(name)}-${TEST_ENV_NUMBER:-1}.xml"
    end

    def name_for_mode(mode)
      case mode.to_s
      when "focused" then focused_name
      when "ci" then ci_name
      else full_name
      end
    end

    def extra_json_output(name, suffix)
      ".syrus/rspec-json/#{artifact_name(name)}-#{suffix}.json"
    end

    def extra_junit_output(name, suffix)
      File.join(File.dirname(junit_output(name)), "parallel-#{File.basename(junit_output(name), ".*")}", "#{artifact_name(name)}-#{suffix}.xml")
    end

    def tag_args_for_env(args)
      leading_tag_args(args).join(" ")
    end

    def leading_tag_args(args)
      tags = []
      index = 0
      while args[index].to_s == "--tag"
        tags << args[index].to_s
        tags << args[index + 1].to_s if args[index + 1].present?
        index += 2
      end
      tags
    end

    def test_path_args(args)
      args.drop(leading_tag_args(args).length)
    end

    def tag_args_for(mode)
      include_tags = tags_for(mode, "include")
      exclude_tags = tags_for(mode, "exclude")
      include_tags.flat_map { |tag| [ "--tag", tag ] } +
        exclude_tags.flat_map { |tag| [ "--tag", "~#{tag}" ] }
    end

    def tags_for(mode, polarity)
      nested = config["tags"].is_a?(Hash) ? config["tags"].deep_stringify_keys : {}
      aliases = mode == "full" ? %w[full fast] : [ mode ]
      values = []
      values.concat(Array(config["#{polarity}_tags"]))
      aliases.each do |name|
        values.concat(Array(config["#{name}_#{polarity}_tags"]))
        values.concat(Array(nested.dig(name, polarity)))
        values.concat(Array(nested["#{name}_#{polarity}"]))
      end
      values.concat(Array(nested[polarity]))

      if polarity == "exclude" && %w[full focused].include?(mode) && values.empty?
        values << "ci_only"
      end

      values.map(&:to_s).map(&:strip).reject(&:empty?).uniq
    end

    def focused_selector_ruby
      replacements = {
        "__SYRUS_SCOPE__" => focused_scope.inspect,
        "__SYRUS_PROJECT_PATH__" => project_path.to_s.inspect,
        "__SYRUS_FOCUSED_EXCLUDE__" => (focused_exclude + excluded_spec_paths).uniq.inspect
      }
      replacements.reduce(focused_selector_template) { |script, (marker, value)| script.sub(marker) { value } }
    end

    def focused_selector_template
      <<~'RUBY'
        current_branch = `git rev-parse --abbrev-ref HEAD 2>/dev/null`.strip
        origin_head = `git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null`.strip
        explicit_base_refs = [
          ENV["SYRUS_RSPEC_BASE_REF"],
          ENV["SYRUS_BASE_REF"],
          ENV["SYRUS_DEFAULT_BRANCH"],
          ENV["GITHUB_BASE_REF"]
        ].compact.flat_map do |ref|
          ref = ref.to_s.strip
          next [] if ref.empty?

          ref.start_with?("origin/", "refs/") ? [ ref ] : [ "origin/#{ref}", ref ]
        end
        refs = `git for-each-ref --format='%(refname:short)' refs/remotes/origin refs/heads 2>/dev/null`.lines.map(&:strip)
        remote_refs = refs.grep(%r{\Aorigin/}).reject { |ref| ref == "origin/HEAD" || ref == "origin/#{current_branch}" }
        local_refs = refs.reject { |ref| ref.start_with?("origin/") || ref == current_branch }
        unique_remote_ref = remote_refs.first if remote_refs.size == 1
        unique_local_ref = local_refs.first if local_refs.size == 1
        candidates = [
          *explicit_base_refs,
          origin_head,
          "origin/main",
          "origin/master",
          "main",
          "master",
          unique_remote_ref,
          unique_local_ref
        ].compact.map(&:to_s).map(&:strip).reject(&:empty?).uniq
        base = candidates.find { |ref| system("git", "rev-parse", "--verify", "#{ref}^{commit}", out: File::NULL, err: File::NULL) }
        unless base
          warn "Could not resolve a base ref for focused RSpec selection"
          exit 0
        end
        scope = __SYRUS_SCOPE__
        project_path = __SYRUS_PROJECT_PATH__
        prefixed = ->(path) { project_path.empty? ? path : File.join(project_path, path) }
        relative = ->(path) { project_path.empty? ? path : path.delete_prefix("#{project_path}/") }
        matches_scope = ->(path) { scope.empty? || scope.any? { |pattern| File.fnmatch?(pattern, path, File::FNM_DOTMATCH) } }
        changed = `git diff --name-only --diff-filter=ACMR #{base}...HEAD -- "*.rb"`.lines.map(&:strip)
        project_matches = ->(path) { project_path.empty? || path.start_with?("#{project_path}/") }
        scoped_changed = changed.select { |path| project_matches.call(path) && matches_scope.call(relative.call(path)) }
        if scoped_changed.empty?
          puts "__SYRUS_NO_SCOPED_RUBY_CHANGES__"
          exit 0
        end
        specs = scoped_changed.flat_map do |path|
          rel = relative.call(path)
          if rel.start_with?("spec/") && rel.end_with?("_spec.rb")
            [ path ]
          else
            stem = rel.sub(/\.rb\z/, "")
            [
              "#{stem}_spec.rb",
              "spec/#{stem}_spec.rb",
              rel.start_with?("app/") ? "spec/#{rel.delete_prefix("app/").sub(/\.rb\z/, "_spec.rb")}" : nil,
              rel.start_with?("lib/") ? "spec/#{rel.delete_prefix("lib/").sub(/\.rb\z/, "_spec.rb")}" : nil,
              rel.start_with?("lib/") ? "spec/lib/#{rel.delete_prefix("lib/").sub(/\.rb\z/, "_spec.rb")}" : nil
            ].compact.map { |candidate| prefixed.call(candidate) }
          end
        end
        selected = specs.uniq.sort.select { |path| File.exist?(path) }
        if selected.empty?
          # No spec shares a changed file's name: look for specs that mention
          # the changed constants instead (app/services/foo/bar_baz.rb ->
          # Foo::BarBaz, and the bare BarBaz).
          constants = scoped_changed.flat_map do |path|
            rel = relative.call(path).sub(/\A(?:app\/[^\/]+|lib)\//, "").sub(/\.rb\z/, "")
            camel = rel.split("/").map { |part| part.split("_").map(&:capitalize).join }
            [ camel.join("::"), camel.last ]
          end.uniq.reject { |name| name.length < 4 }
          spec_root = prefixed.call("spec")
          if Dir.exist?(spec_root) && constants.any?
            pattern = Regexp.union(constants.map { |name| /\b#{Regexp.escape(name)}\b/ })
            selected = Dir.glob(File.join(spec_root, "**", "*_spec.rb")).sort.select do |spec|
              File.read(spec).match?(pattern)
            rescue StandardError
              false
            end
          end
        end
        excluded_paths = __SYRUS_FOCUSED_EXCLUDE__
        excluded = ->(spec) do
          normalized = spec.delete_prefix("./")
          excluded_paths.any? do |path|
            path = path.delete_prefix("./")
            path.end_with?("/") ? normalized.start_with?(path) : (normalized == path || normalized.start_with?("#{path}/"))
          end
        end
        skipped = selected.select { |spec| excluded.call(spec) }
        if skipped.any?
          warn "[rspec] focused selection: not running #{skipped.size} spec file(s) listed in focused_exclude " \
               "or exclude_paths (another grader runs them): #{skipped.join(", ")}"
          selected -= skipped
        end
        # The base is known and Ruby changed, but no spec covers it. The full
        # suite cannot finish inside a focused grader's budget, so say so and
        # leave it to the full RSpec graders that run before landing.
        puts(selected.empty? ? "__SYRUS_NO_FOCUSED_SPECS__" : selected)
      RUBY
    end

    def grade_step(name:, run:, phases:, mode:, junit_output:, coverage:, when_files_changed: nil, shard: nil, label_suffix: nil)
      suffix = label_suffix || (shard && "#{shard['index']}/#{shard['count']}")
      Syrus::Host::GraderStep.new(
        name: name,
        display_name: [ display_name_for(mode), suffix ].compact.join(" "),
        run: run,
        ci: nil,
        phases: phases,
        description: description_for(mode),
        required: required?,
        timeout_minutes: timeout_minutes(mode),
        when_files_changed: when_files_changed,
        junit_output: junit_output,
        failures: failures,
        base_retry: base_retry,
        deps: configured_deps,
        resources: resource_request_for(mode, shard: shard),
        metadata: {
          "grader_type" => self.class.type_name,
          "grader_framework" => "rspec",
          "grader_mode" => mode,
          "runtime_profile_destination" => parallel_rspec_enabled_for?(mode) ? parallel_runtime_log(mode) : nil,
          "result_outputs" => [ { "artifact" => junit_output, "format" => "junit" } ],
          "coverage_outputs" => coverage ? [
            { "artifact" => "coverage/.resultset.json", "format" => "simplecov" },
            { "artifact" => "coverage/lcov.info", "format" => "lcov" }
          ] : [],
          "filter_capabilities" => {
            "changed_files" => mode == "focused",
            "failed_cases" => true,
            "ci" => mode == "ci",
            "coverage" => coverage
          }
        }.merge(mode == "ci" ? { "supersedes" => full_name } : {})
         .merge(shard ? {
           "shard" => shard,
           # Every shard of a round reads the same suite-wide runtime profile
           # (see shard_files_command); a grader input materializer writes it.
           "shard_runtime_profile_destination" => shard_runtime_profile_path,
           "shard_runtime_profile_key" => ci_name
         } : {})
      )
    end
  end
end
