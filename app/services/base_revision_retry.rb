require "digest"
require "set"
require "fileutils"
require "shellwords"
require "tempfile"
require "tmpdir"

class BaseRevisionRetry
  TIMEOUT_SECONDS = 10.minutes
  OUTPUT_INLINE_BYTES = 16 * 1024
  # Where a focused retry's machine-readable result can land. The grader step's
  # own `junit_output` is written by the grader's full command (for rspec, the
  # pass that merges per-worker XML); a focused retry runs `bin/rspec-worker`
  # directly instead, which writes to its own RSPEC_JUNIT_DIR and never
  # produces that merged file. Searching only the grade-output directory
  # therefore found nothing and fell through to parsing progress-formatter
  # dots, which carry no per-case results. A focused retry is a single
  # process, so there is exactly one file to find here.
  JUNIT_SEARCH_GLOBS = [
    ".syrus/rspec-junit/**/*.xml",
    ".syrus/grade-output/**/*.{xml,junit}"
  ].freeze
  # Where this retry asks a focused command to write its own results. The base
  # checkout is linked from the candidate grader's prepared checkout, and
  # `.syrus` is copied into it whole -- so without a fresh, retry-owned
  # directory the candidate's merged junit and per-worker XML sit in the base
  # checkout looking exactly like base results. Parsing them compared the
  # candidate with itself, and every failure read as inherited.
  FRESH_OUTPUT_DIR = ".syrus/base-retry-output".freeze
  STALE_ARTIFACT_DIRS = %w[.syrus/rspec-json].freeze

  Result = Data.define(:ran, :inherited, :reason, :command, :base_failed_identities, :introduced_failed_identities, :output, :method)
  CommandExecution = Data.define(:result, :skip_reason) do
    def interrupted? = skip_reason.present?
    def success? = result.success?
  end

  def self.call(...)
    new(...).call
  end

  def initialize(workflow:, grader_step:, base_sha:, failed_cases: [], log:, command: nil,
    require_candidate_pass: false, candidate_files: [], require_failed_test_evidence: false,
    expected_failure_files: nil)
    @workflow = workflow
    @grader_step = grader_step
    @base_sha = base_sha.to_s
    @failed_cases = Array(failed_cases)
    @log = log
    @command_override = command.to_s.strip.presence
    @require_candidate_pass = require_candidate_pass
    @candidate_files = Array(candidate_files)
    @require_failed_test_evidence = require_failed_test_evidence
    @expected_failure_files = Array(expected_failure_files || candidate_files)
  end

  def call
    config = base_retry_config
    return skipped("no_base_retry_config") unless config
    return skipped("base_is_candidate_revision") if base_is_candidate_revision?

    return run_full_command if @command_override || config.fetch("strategy") == "full_command"

    return skipped("no_structured_cases") if @failed_cases.empty?

    comparable = comparable_main_grader_result
    return comparable if comparable

    command = focused_command(config)
    return skipped("focused_command_unavailable") if command.blank?

    output = +""
    parsed = nil
    execution = nil
    Dir.mktmpdir("syrus-brr-", base_checkout_parent) do |dir|
      checkout_path = Pathname.new(dir).join("base")
      materialization = materialize_base_checkout!(checkout_path)
      begin
        clear_parse_artifacts!(checkout_path)
        preexisting = parse_artifact_paths(checkout_path)
        @log.call("[brr:#{grader_name}] running failed tests at base #{@base_sha.first(9)} in a #{materialization} checkout: #{redacted_command(command)}")
        execution = run_command(command, checkout_path, output, extra_env: fresh_output_env)
        parsed = parse_result(output, checkout_path, ignore: preexisting) unless execution.interrupted?
      ensure
        release_base_checkout!(checkout_path, materialization)
      end
    end

    return skipped(execution.skip_reason, command: command, output: output) if execution.interrupted?
    return skipped("base_retry_output_not_parseable", command: command, output: output) unless parsed

    candidate = @failed_cases.map { |test_case| identity_for(test_case) }.compact.uniq.sort
    # A base-side error can be caused by the temporary worktree lacking
    # prepared dependencies or generated artifacts. The candidate evidence
    # carries identities but no normalized status or failure signature, so an
    # error with the same identity is not enough to prove the PR failure was
    # inherited.
    #
    # Errors are compared, not dropped: a candidate error is one of the
    # candidate identities, and it reads as inherited only when the base
    # *failed* the same example. A base error never excuses it.
    base = parsed.cases.select { |test_case| test_case.status == "failed" }
                 .filter_map { |test_case| TestCaseIdentity.for(test_case) }
                 .uniq
                 .sort
    introduced = introduced_identities(candidate, base)
    inherited = candidate.any? && introduced.empty?
    if inherited && (contradiction = base_passed_evidence)
      return contradicted(contradiction, command: command, base: base, output: output, method: "focused_files")
    end

    Result.new(
      ran: true,
      inherited: inherited,
      reason: inherited ? "base_retry_failed_cases_match" : "base_retry_found_introduced_cases",
      command: redacted_command(command),
      base_failed_identities: base,
      introduced_failed_identities: introduced,
      output: output_tail(output),
      method: "focused_files"
    )
  rescue StandardError => e
    skipped("base_retry_error: #{e.class}: #{e.message}")
  end

  private

  # A bare `git worktree add` holds only tracked files, and vendor/bundle and
  # node_modules are not tracked -- so the focused command's `bundle check`
  # failed and it installed the whole bundle from scratch, single-job, inside a
  # ten-minute timeout it could not meet. Every rspec base retry was recorded
  # as base_retry_output_not_parseable, which left `allow_inherited` unable to
  # dismiss an inherited or flaky failure: 15 of 17 retries on one production
  # day, each of which then cost a second grade iteration.
  #
  # Link the grader's own prepared checkout instead and move it to the base
  # revision. The dependencies are already there, so `bundle check` passes;
  # hard links make the copy effectively free; and `.git` is a private copy in
  # a linked tree, which is what lets this checkout rewrite HEAD without
  # touching the tree the other graders on this host are reading.
  def materialize_base_checkout!(checkout_path)
    linked = ImmutableSourceCheckoutLinkTree.link(
      source: workspace_path,
      destination: checkout_path,
      log: ->(message) { @log.call("[brr:#{grader_name}] #{message}") }
    )
    unless linked.linked?
      @log.call("[brr:#{grader_name}] could not link the prepared checkout (#{linked.reason}); falling back to a worktree without dependencies")
      git("worktree", "add", "--detach", checkout_path.to_s, @base_sha)
      return "worktree"
    end

    GitRunner.new.run(
      "checkout", "--detach", @base_sha,
      chdir: checkout_path.to_s,
      env: { "GIT_TERMINAL_PROMPT" => "0" }
    )
    "linked"
  end

  # The link tree is made of hard links, which cannot cross filesystems. The
  # system temp directory is a different filesystem from the workflow scratch
  # volume on production workers, so a base checkout under it never linked:
  # every base retry fell back to a dependency-less worktree and spent its
  # timeout reinstalling the bundle. A sibling of the prepared checkout is on
  # the same volume by construction.
  def base_checkout_parent
    parent = Pathname.new(workspace_path.to_s).dirname
    FileUtils.mkdir_p(parent)
    parent.to_s
  end

  def release_base_checkout!(checkout_path, materialization)
    return git("worktree", "remove", "--force", checkout_path.to_s) if materialization == "worktree"

    FileUtils.rm_rf(checkout_path.to_s)
  end

  def run_full_command
    command = @command_override || @grader_step.details.to_h["command"].to_s.strip
    return skipped("no_grader_command") if command.blank?

    candidate_result = run_candidate_command(command) if @require_candidate_pass
    return candidate_result if candidate_result

    output = +""
    execution = nil
    parsed = nil
    Dir.mktmpdir("syrus-brr-", base_checkout_parent) do |dir|
      checkout_path = Pathname.new(dir).join("base")
      materialization = materialize_base_checkout!(checkout_path)
      begin
        overlay_candidate_files!(checkout_path)
        clear_parse_artifacts!(checkout_path)
        @log.call("[brr:#{grader_name}] running full grader at base #{@base_sha.first(9)} in a #{materialization} checkout: #{redacted_command(command)}")
        execution = run_command(command, checkout_path, output)
        parsed = parse_result(output, checkout_path) if @require_failed_test_evidence && !execution.interrupted?
      ensure
        release_base_checkout!(checkout_path, materialization)
      end
    end

    return skipped(execution.skip_reason, command: command, output: output) if execution.interrupted?
    if @require_failed_test_evidence && !failed_test_evidence?(parsed)
      return Result.new(
        ran: true, inherited: false, reason: "base_retry_missing_failed_test_evidence",
        command: redacted_command(command), base_failed_identities: [], introduced_failed_identities: [],
        output: output_tail(output), method: "full_command"
      )
    end

    candidate_fingerprint = output_fingerprint(@grader_step.details.to_h["output"])
    base_fingerprint = output_fingerprint(output)
    # A non-test grader has no structured failed-case identity to compare,
    # so "inherited" can only mean "the base revision also fails this exact
    # command." Requiring the output to match byte-for-byte would miss a
    # flaky/nondeterministic grader (a simulator, a build with timestamps or
    # ordering noise) that fails on both revisions but not identically --
    # exactly the case this whole-command strategy exists to cover. The
    # fingerprint match is still recorded (see full_command_reason) so the
    # UI can distinguish "same failure" from "also fails, differently."
    inherited = !execution.success?
    if inherited && (contradiction = base_passed_evidence)
      return contradicted(contradiction, command: command, base: [], output: output, method: "full_command")
    end

    Result.new(
      ran: true,
      inherited: inherited,
      reason: full_command_reason(execution, candidate_fingerprint, base_fingerprint, inherited),
      command: redacted_command(command),
      base_failed_identities: [],
      introduced_failed_identities: [],
      output: output_tail(output),
      method: "full_command"
    )
  end

  def run_candidate_command(command)
    output = +""
    @log.call("[brr:#{grader_name}] verifying focused command at the candidate revision: #{redacted_command(command)}")
    execution = run_command(command, workspace_path, output)
    return skipped(execution.skip_reason, command: command, output: output) if execution.interrupted?
    return if execution.success?

    Result.new(
      ran: true,
      inherited: false,
      reason: "candidate_command_failed",
      command: redacted_command(command),
      base_failed_identities: [],
      introduced_failed_identities: [],
      output: output_tail(output),
      method: "candidate_command"
    )
  end

  def overlay_candidate_files!(checkout_path)
    return if @candidate_files.empty?

    source_root = workspace_path.realpath
    destination_root = checkout_path.realpath
    @candidate_files.each do |path|
      relative = Pathname.new(path.to_s).cleanpath
      raise ArgumentError, "candidate file must be a relative workspace path" if relative.absolute? || relative.each_filename.first == ".."

      source = source_root.join(relative)
      raise ArgumentError, "candidate file is unavailable: #{relative}" unless source.file?
      source = source.realpath
      unless source.to_s.start_with?("#{source_root}#{File::SEPARATOR}")
        raise ArgumentError, "candidate file must stay inside the workspace: #{relative}"
      end

      destination = destination_root.join(relative)
      parent = destination_root
      relative.dirname.each_filename do |component|
        parent = parent.join(component)
        raise ArgumentError, "candidate file destination cannot traverse a symlink: #{relative}" if parent.symlink?
        Dir.mkdir(parent) unless parent.exist?
      end
      raise ArgumentError, "candidate file destination cannot be a symlink: #{relative}" if destination.symlink?
      FileUtils.cp(source, destination)
    end
  end

  def failed_test_evidence?(parsed)
    expected_paths = @expected_failure_files.map { |path| Pathname.new(path.to_s).cleanpath.to_s }
    parsed && parsed.cases.any? do |test_case|
      test_case.status == "failed" && expected_paths.include?(Pathname.new(test_case.file_path.to_s).cleanpath.to_s)
    end
  end

  # Every path that reads results out of the base checkout runs this first.
  # The checkout is the candidate grader's prepared tree moved to the base
  # revision, so whatever result files the candidate's own grade wrote are
  # still in it until they are removed here.
  def clear_parse_artifacts!(checkout_path)
    junit_path = @grader_step.details.to_h["junit_output"].to_s.strip.presence
    FileUtils.rm_f(confined_checkout_path(checkout_path, junit_path)) if junit_path
    [ *JUNIT_SEARCH_GLOBS, *STALE_ARTIFACT_DIRS.map { |dir| "#{dir}/**/*" }, "#{FRESH_OUTPUT_DIR}/**/*" ].each do |glob|
      Dir.glob(checkout_path.join(glob).to_s).each do |path|
        next unless File.file?(path) || File.symlink?(path)

        relative = Pathname.new(path).relative_path_from(checkout_path)
        FileUtils.rm_f(confined_checkout_path(checkout_path, relative))
      end
    end
  end

  # What is left after clearing. Anything a retry parses must not be in this
  # set: a result file that survived the clear predates the base run and says
  # nothing about the base revision.
  def parse_artifact_paths(checkout_path)
    candidates = [ *JUNIT_SEARCH_GLOBS, "#{FRESH_OUTPUT_DIR}/**/*.{xml,junit}" ].flat_map do |glob|
      Dir.glob(checkout_path.join(glob).to_s)
    end
    junit_path = @grader_step.details.to_h["junit_output"].to_s.strip.presence
    candidates << checkout_path.join(junit_path).to_s if junit_path && checkout_path.join(junit_path).file?
    candidates.map { |path| File.expand_path(path) }.to_set
  end

  # Relative, so it resolves inside the base checkout under any execution
  # backend that mounts only the checkout. `bin/rspec-worker` honours both.
  def fresh_output_env
    {
      "RSPEC_JUNIT_DIR" => "#{FRESH_OUTPUT_DIR}/junit",
      "RSPEC_JSON_DIR" => "#{FRESH_OUTPUT_DIR}/json"
    }
  end

  # Defence in depth. "The base fails this too" is contradicted when the
  # latest conclusive record for the very same base commit says the grader
  # passed there: its own conclusion, or base-branch health that graded that
  # commit healthy. A real inherited failure has no such record, so declining
  # here can only cost a dismissal, never let a failure through.
  def base_passed_evidence
    repository = @workflow.job.repository
    conclusion = GraderConclusion
      .where(repository: repository, commit_sha: @base_sha, grader_name: grader_name, status: %w[passed failed])
      .latest_first
      .first
    return { "source" => "grader_conclusion", "grader_conclusion_id" => conclusion.id } if conclusion&.status == "passed"
    return if conclusion

    check = BaseBranchHealth.checks
      .where(repository: repository, sha: @base_sha, grader_health: %w[healthy broken])
      .recent
      .first
    return unless check && check.grader_health.to_s == "healthy"

    { "source" => "base_branch_health", "health_check_id" => check.id }
  rescue StandardError => e
    @log.call("[brr:#{grader_name}] could not read base-revision pass evidence: #{e.class}: #{e.message}")
    nil
  end

  def contradicted(evidence, command:, base:, output:, method:)
    @log.call("[brr:#{grader_name}] base retry read the failure as inherited, but #{evidence["source"]} records #{grader_name} passing at #{@base_sha.first(9)}; the failure stands")
    Result.new(
      ran: true,
      inherited: false,
      reason: "base_retry_contradicted_by_base_pass",
      command: command && redacted_command(command),
      base_failed_identities: base,
      introduced_failed_identities: [],
      output: output && output_tail(output),
      method: method
    )
  end

  def confined_checkout_path(checkout_path, path)
    root = checkout_path.realpath
    relative = Pathname.new(path.to_s).cleanpath
    if relative.absolute? || relative.each_filename.first == ".."
      raise ArgumentError, "artifact path must stay inside the base checkout: #{path}"
    end

    parent = root
    relative.dirname.each_filename do |component|
      parent = parent.join(component)
      if parent.symlink?
        raise ArgumentError, "artifact path cannot traverse a symlink: #{path}"
      end
    end
    root.join(relative)
  end

  def skipped(reason, command: nil, output: nil)
    Result.new(
      ran: false,
      inherited: false,
      reason: reason,
      command: command && redacted_command(command),
      base_failed_identities: [],
      introduced_failed_identities: [],
      output: output && output_tail(output),
      method: nil
    )
  end

  def comparable_main_grader_result
    conclusion = GraderConclusion
      .where(
        repository: @workflow.job.repository,
        commit_sha: @base_sha,
        grader_name: grader_name,
        status: "failed"
      )
      .joins(:workflow)
      .where(workflows: { trigger_kind: "main_grader" })
      .latest_first
      .first
    return unless conclusion&.run
    return unless conclusion.step&.details.to_h["command"].to_s == @grader_step.details.to_h["command"].to_s

    base_cases = TestEvidenceLookup.failed_test_cases_for(conclusion.run, grader_name)
    return if base_cases.empty?

    candidate = @failed_cases.map { |test_case| identity_for(test_case) }.compact.uniq.sort
    base = base_cases.map { |test_case| identity_for(test_case) }.compact.uniq.sort
    introduced = introduced_identities(candidate, base)
    inherited = candidate.any? && introduced.empty?
    @log.call("[brr:#{grader_name}] reused comparable main-grader result for #{@base_sha.first(9)}")
    Result.new(
      ran: true,
      inherited: inherited,
      reason: inherited ? "base_retry_main_grader_failed_cases_match" : "base_retry_main_grader_found_introduced_cases",
      command: nil,
      base_failed_identities: base,
      introduced_failed_identities: introduced,
      output: nil,
      method: "main_grader_result"
    )
  end

  def focused_command(config)
    return interpolate_explicit_command(config.fetch("command")) if config.fetch("strategy") == "command"
    return files_as_args_command if config.fetch("strategy") == "files_as_args"

    context = Syrus::Plugin::Context::GraderContext.new(
      name: grader_name, command: @grader_step.details.to_h["command"], failed_cases: @failed_cases,
      base_retry: config, project_path: @grader_step.details.to_h["project_path"], operation: :command
    )
    Syrus::Plugin::Dispatch.call(:ecosystem, :focused_tests, context)&.to_s&.strip&.presence
  end

  def base_retry_config
    raw = @grader_step.details.to_h["base_retry"]
    return nil if raw.blank?
    return { "strategy" => "command", "command" => raw } if raw.is_a?(String)

    config = raw.to_h.stringify_keys
    strategy = config["strategy"].to_s
    return nil if strategy.blank?

    config.merge("strategy" => strategy)
  end

  def interpolate_explicit_command(command)
    files = @failed_cases.filter_map { |test_case| test_case["file_path"].presence }.uniq.sort
    FocusedTestCommandTemplate.interpolate(
      command,
      files: files,
      failed_count: @failed_cases.size
    )
  end

  def files_as_args_command
    files = @failed_cases.filter_map { |test_case| test_case["file_path"].presence }.uniq.sort
    return nil if files.empty?

    "#{@grader_step.details.to_h['command']} #{Shellwords.join(files)}"
  end

  def run_command(command, chdir, output, extra_env: {})
    result = ProcessRunner.new(
      env: env.merge(extra_env),
      command: [ "bash", "-c", command ],
      mounts: ProcessRunner.mounts(chdir),
      network: "grader",
      timeout: TIMEOUT_SECONDS,
      kind: "grader",
      run: @grader_step.latest_run,
      workflow: @workflow,
      display_command: redacted_command(command),
      on_output_chunk: ->(chunk) { output << chunk }
    ).run
    # The chunks are raw pipe bytes, so the accumulator is ASCII-8BIT by now.
    # Decode the whole stream once it is complete: the fingerprint compares it
    # with the candidate's UTF-8 output, and the tail goes into Step#details.
    output.replace(ProcessOutput.utf8(output))

    if result.timed_out?
      output << "\n[brr] timed out after #{TIMEOUT_SECONDS.to_i}s\n"
      return CommandExecution.new(result: result, skip_reason: "base_retry_timed_out")
    end
    if result.operator_killed?
      output << "\n[brr] operator killed\n"
      return CommandExecution.new(result: result, skip_reason: "base_retry_operator_killed")
    end

    CommandExecution.new(result: result, skip_reason: nil)
  end

  def parse_result(output, checkout_path, ignore: Set.new)
    fresh = ->(path) { !ignore.include?(File.expand_path(path.to_s)) }
    junit_path = @grader_step.details.to_h["junit_output"].to_s.strip.presence
    if junit_path
      path = checkout_path.join(junit_path)
      return JunitXmlParser.parse(path.read) if path.file? && fresh.call(path)
    end
    [ "#{FRESH_OUTPUT_DIR}/**/*.{xml,junit}", *JUNIT_SEARCH_GLOBS ].each do |glob|
      Dir.glob(checkout_path.join(glob).to_s).sort.each do |path|
        next unless fresh.call(path)

        return JunitXmlParser.parse(File.read(path))
      rescue JunitXmlParser::ParseError
        next
      end
    end

    parse_output(output)
  rescue JunitXmlParser::ParseError
    parse_output(output)
  end

  def parse_output(output)
    Tempfile.create([ "syrus-brr", ".log" ]) do |file|
      file.write(output)
      file.flush

      Syrus::PluginRegistry.providers_for("test_insights:parser").each do |provider|
        match = Syrus::PluginInvocation.call(
          extension_point: "test_insights:parser", provider:, operation: :can_parse?, on_decline: false
        ) { provider.can_parse?(output_path: file.path, format_hint: nil) }
        next unless Syrus::PluginInvocation.value(match)

        result = Syrus::PluginInvocation.call(
          extension_point: "test_insights:parser", provider:, operation: :call, on_decline: nil
        ) { provider.call(output_path: file.path, format_hint: nil) }
        parsed = Syrus::PluginInvocation.value(result)
        return parsed if parsed
      end

      begin
        return JunitXmlParser.parse(output)
      rescue JunitXmlParser::ParseError
        return nil
      end
    end
  end

  # A comparison against the revision under test proves nothing: every
  # failure reproduces, so every failure reads as inherited. A main grader's
  # merge-base with main is its own HEAD, and its allow_inherited graders
  # therefore excused every real test failure on main -- main graded healthy
  # while a localization-debt spec failed on it in CI.
  def base_is_candidate_revision?
    return false if @base_sha.blank?

    head = git("rev-parse", "HEAD").to_s.strip
    return false if head.blank?

    head == @base_sha || (@base_sha.length >= 7 && head.start_with?(@base_sha))
  rescue GitRunner::GitError
    false
  end

  def git(*args)
    GitRunner.new.run(*args, chdir: workspace_path.to_s, env: { "GIT_TERMINAL_PROMPT" => "0" })
  end

  def workspace_path
    StepWorkspace.for(@grader_step, log: @log).path
  end

  def env
    ProcessRunner.forwarded_env(
      Steps::Prepare.prep_env_forward,
      extra: WorkspaceDependencyEnv.for(workspace_path).merge(
        Steps::Prepare.prep_extra_env(scope: PrepareScope.for_workflow(@workflow), workspace_path: workspace_path)
      )
    )
  end

  def grader_name
    @grader_step.details.to_h["name"].to_s
  end

  def identity_for(test_case)
    TestCaseIdentity.for(test_case)
  end

  # Native RSpec text can occasionally omit the location while retaining the
  # full example name. Treat that deliberately lossy `unknown` suite as a
  # fallback only when the name identifies exactly one candidate and one base
  # failure. This repairs comparisons across structured and text ingestion
  # without merging genuinely ambiguous examples that share a description.
  def introduced_identities(candidate, base)
    candidate.reject do |identity|
      next true if base.include?(identity)

      name = identity.split(TestCaseIdentity::SEPARATOR, 2).last
      candidate_matches = candidate.count { |value| value.split(TestCaseIdentity::SEPARATOR, 2).last == name }
      base_matches = base.select { |value| value.split(TestCaseIdentity::SEPARATOR, 2).last == name }
      candidate_matches == 1 && base_matches.one? && base_matches.first.start_with?("unknown#{TestCaseIdentity::SEPARATOR}")
    end
  end

  # byteslice with a negative offset past the start of the string is nil, which
  # safe_byteslice turns into "" -- so asking for the last 16 KiB of anything
  # shorter than 16 KiB threw the whole thing away. Every retry output this
  # records is well under that, which is how a declined retry came to be
  # recorded with no output at all.
  #
  # The tail is stored in a JSON attribute, so it is decoded to valid UTF-8
  # here as well as in run_command: a run that raised mid-stream reaches
  # skipped with the raw bytes still in the accumulator.
  def output_tail(output)
    ProcessOutput.tail(output, OUTPUT_INLINE_BYTES)
  end

  def full_command_reason(status, candidate_fingerprint, base_fingerprint, inherited)
    return "base_retry_full_command_base_passed" if status&.success?
    return "base_retry_full_command_timed_out" unless inherited

    return "base_retry_full_command_failed_same_output" if candidate_fingerprint.present? && candidate_fingerprint == base_fingerprint
    return "base_retry_full_command_missing_output_fingerprint" if candidate_fingerprint.blank? || base_fingerprint.blank?

    "base_retry_full_command_failed_different_output"
  end

  def output_fingerprint(output)
    normalized = output.to_s
      .encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "?")
      .gsub(/\e\[[0-9;]*m/, "")
      .gsub(%r{/[^\s:]+/}, "/…/")
      .gsub(/\b0x[0-9a-f]+\b/i, "0x…")
      .gsub(/\b\d+\.\d+s\b/, "N.Ns")
      .gsub(/\s+/, " ")
      .strip
    return nil if normalized.blank?

    Digest::SHA256.hexdigest(normalized)
  end

  def redacted_command(command)
    CommandRedactor.redact(command)
  end
end
