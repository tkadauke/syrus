# A typed answer to "which program does this command need that this worker
# does not have?", found by looking the programs up on PATH rather than by
# reading the failed command's output. The execution probes for missing tools
# such as xcodegen and mise use it, so the tool's identity is a probe result.
#
# Only the programs a command starts with are probed (each `&&`, `||`, `;` or
# `|` segment, looking through `VAR=value`, `env`, `exec` and `mise exec ...
# --` wrappers). A tool invoked deeper inside a script is out of reach, and
# the probe says nothing about it.
module ToolProbe
  module_function

  PROBE_TIMEOUT = 10
  # A repository-controlled command can name arbitrarily many programs; the
  # probe looks at the first few and stops once the total budget is spent, so
  # classifying one failure cannot cost an unbounded number of executions.
  MAX_PROBED_PROGRAMS = 5
  TOTAL_PROBE_BUDGET = 30
  # The probe script's own "looked it up and it is not there" status, distinct
  # from a timeout, a kill or any other failure to run the probe at all.
  NOT_FOUND_EXIT = 111

  SHELL_BUILTINS = (%w[cd export set unset echo test source eval exec exit true false if then fi for do done while case esac read printf umask ulimit wait trap] + [ "[", ".", ":" ]).freeze
  WRAPPERS = %w[env exec command nohup time].freeze
  SEGMENT_SPLIT = /&&|\|\||;|\||\n/

  # The first program the command needs that the target lacks, or nil when
  # every probed program resolves (or none is probeable). +available+ is asked
  # about each program and answers for the *execution target*, not for this
  # process: see .on_target. It answers true (found), false (affirmatively
  # not found) or nil (inconclusive); only false names a missing program.
  def first_missing(command, &available)
    raise ArgumentError, "first_missing needs an availability probe" unless available

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TOTAL_PROBE_BUDGET
    programs(command).first(MAX_PROBED_PROGRAMS).find do |program|
      next false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      available.call(program) == false
    end
  end

  # The probe a failed command's own execution target answers: `command -v`
  # run through ProcessRunner with the environment, mounts and workflow of
  # the command that failed, so an alternate execution backend answers for
  # itself rather than the Rails host's filesystem being consulted.
  def on_target(env:, mounts:, run:, workflow:, runner: ProcessRunner)
    lambda do |program|
      begin
        result = runner.new(
          env: env, command: [ "bash", "-c", "command -v -- \"$1\" >/dev/null || exit #{NOT_FOUND_EXIT}", "probe", program ],
          mounts: mounts, network: "prepare", timeout: PROBE_TIMEOUT, kind: "prepare",
          run: run, workflow: workflow
        ).run
      rescue StandardError => e
        # No answer from the target is an inconclusive probe, never a missing
        # tool, and must not replace the prepare failure being classified.
        Rails.logger.warn("ToolProbe: probing #{program} raised #{e.class}: #{e.message}")
        next nil
      end
      next true if result.success?

      conclusive = !result.timed_out? && !result.silent_timed_out? && !result.stopped && !result.operator_killed
      conclusive && result.exit_status == NOT_FOUND_EXIT ? false : nil
    end
  end

  # The program a shell-127 failure is missing, found on the target; nil for
  # any other failure or when every program resolves there.
  def missing_for(failure, **target)
    failure = failure.to_h.stringify_keys
    return nil unless failure["exit_status"].to_i == FailureProblems::Prepare::MISSING_EXECUTABLE_EXIT

    first_missing(failure["command"].to_s, &on_target(**target))
  end

  def programs(command)
    command.to_s.split(SEGMENT_SPLIT).flat_map { |segment| segment_programs(segment.split) }.uniq
  end

  # `mise exec go@1 -- go test` needs mise, and the tool after `--`.
  def segment_programs(words)
    lead = program_of(words)
    separator = words.index("--")
    after = separator && words[separator + 1]
    [ lead, (after if lead == "mise") ].compact
  end

  def program_of(words)
    words = words.dup
    words.shift while words.first&.match?(/\A\w+=/)
    while (word = words.first) && WRAPPERS.include?(word)
      words.shift
      words.shift while words.first&.match?(/\A\w+=/)
    end
    return nil if words.empty?

    program = words.first
    return nil if SHELL_BUILTINS.include?(program)

    program
  end
end
