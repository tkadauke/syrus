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

  Result = Struct.new(:program, :missing, keyword_init: true)

  SHELL_BUILTINS = (%w[cd export set unset echo test source eval exec exit true false if then fi for do done while case esac read printf umask ulimit wait trap] + [ "[", ".", ":" ]).freeze
  WRAPPERS = %w[env exec command nohup time].freeze
  SEGMENT_SPLIT = /&&|\|\||;|\||\n/

  # The first program the command needs that is not on PATH, or nil when every
  # probed program resolves (or none is probeable).
  def first_missing(command, path: ENV["PATH"])
    programs(command).find { |program| !available?(program, path: path) }
  end

  def available?(program, path: ENV["PATH"])
    return File.executable?(program) && !File.directory?(program) if program.include?("/")

    path.to_s.split(File::PATH_SEPARATOR).any? do |dir|
      candidate = File.join(dir, program)
      File.executable?(candidate) && !File.directory?(candidate)
    end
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
