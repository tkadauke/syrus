# frozen_string_literal: true

# Loaded into every Ruby process of a Syrus grader through RUBYOPT (see
# Ruby::StallDiagnostics), so it runs before the program under test and must
# depend on nothing but core Ruby. It does two things, both inert unless
# Syrus asked for them through the environment:
#
# * With SYRUS_STALL_DIAGNOSTICS_DIR set, it registers this process for stall
#   diagnostics and answers SIGURG by writing every thread's backtrace, plus
#   the RSpec example that is running, to `<dir>/<pid>.dump`. SIGURG because
#   its default action is to do nothing: a stray one can never kill a process.
#
# * With SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS set, it fails any RSpec example
#   that runs longer than that, after printing the same dump to stderr. The
#   failure is raised in the example's own thread, so its backtrace is the
#   line the example was stuck on.
module SyrusStallDump
  SIGNAL = "URG"
  DIR_ENV = "SYRUS_STALL_DIAGNOSTICS_DIR"
  EXAMPLE_TIMEOUT_ENV = "SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS"
  BACKTRACE_LIMIT = 80

  # Not a StandardError: a test's own `rescue => e` must not swallow it. RSpec
  # still records it as the example's failure.
  class ExampleTimeout < Exception; end # rubocop:disable Lint/InheritException

  module_function

  def install
    install_dump_handler
    install_example_timeout
  rescue StandardError => e
    warn "[syrus] stall diagnostics disabled: #{e.class}: #{e.message}"
  end

  def install_dump_handler
    dir = ENV[DIR_ENV]
    return if dir.nil? || dir.empty? || !File.directory?(dir)

    previous = Signal.trap(SIGNAL) { Thread.new { write_dump(dir) } }
    # The program (or something it loaded first) owns this signal already.
    unless [ nil, "DEFAULT", "SYSTEM_DEFAULT" ].include?(previous)
      Signal.trap(SIGNAL, previous)
      return
    end

    @dir = dir
    register
    Process.singleton_class.prepend(ForkHook) if Process.respond_to?(:_fork)
  end

  # A forked child inherits the handler but has its own pid.
  module ForkHook
    def _fork
      pid = super
      SyrusStallDump.register if pid.zero?
      pid
    end
  end

  def register
    return unless @dir

    File.write(File.join(@dir, "#{Process.pid}.ready"), SIGNAL)
  rescue SystemCallError
    nil
  end

  def write_dump(dir)
    path = File.join(dir, "#{Process.pid}.dump")
    File.write("#{path}.tmp", report)
    File.rename("#{path}.tmp", path)
  rescue StandardError => e
    warn "[syrus] stack dump failed: #{e.class}: #{e.message}"
  end

  def report(exclude: Thread.current)
    lines = [ "pid #{Process.pid} #{$PROGRAM_NAME}" ]
    running_examples.each do |thread, example|
      lines << "running example: #{example_label(example)} (thread #{thread_label(thread)})"
    end
    Thread.list.each do |thread|
      next if thread.equal?(exclude)

      lines << "thread #{thread_label(thread)} #{thread.status || 'dead'}"
      Array(thread.backtrace).first(BACKTRACE_LIMIT).each { |frame| lines << "    #{frame}" }
    end
    "#{lines.join("\n")}\n"
  end

  # RSpec keeps the current example in per-thread data, so it is read from
  # each thread rather than through RSpec.current_example, which would answer
  # for the calling thread.
  def running_examples
    return [] unless defined?(::RSpec::Core)

    Thread.list.filter_map do |thread|
      data = thread.respond_to?(:__rspec_local_data) && thread.__rspec_local_data
      example = data && data[:current_example]
      [ thread, example ] if example
    end
  end

  def example_label(example)
    location = example.respond_to?(:location) ? example.location : "?"
    description = example.respond_to?(:full_description) ? example.full_description : example.inspect
    "#{location} #{description}"
  end

  def thread_label(thread)
    name = thread.name
    name && !name.empty? ? "#{name} #{thread.object_id}" : thread.object_id.to_s
  end

  def install_example_timeout
    seconds = Float(ENV.fetch(EXAMPLE_TIMEOUT_ENV, ""), exception: false)
    return unless seconds&.positive?

    Thread.new do
      Thread.current.name = "syrus-example-timeout"
      Thread.current.report_on_exception = false
      watch_examples(seconds)
    end
  end

  def watch_examples(seconds, poll: 1.0, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    started = {}
    loop do
      sleep poll
      now = clock.call
      running = running_examples.to_h { |thread, example| [ [ thread, example.object_id ], example ] }
      started.select! { |key, _| running.key?(key) }
      running.each do |key, example|
        started[key] ||= { at: now, raised: 0 }
        entry = started[key]
        # One raise, then again every 30s in case the example swallowed it.
        next unless now - entry[:at] >= seconds + (entry[:raised] * 30)
        next if entry[:raised] >= 3

        timeout!(key.first, example, seconds)
        entry[:raised] += 1
      end
    end
  end

  def timeout!(thread, example, seconds)
    $stderr.write("\n[syrus] example ran longer than #{seconds.round}s: #{example_label(example)}\n#{report}")
    $stderr.flush
    thread.raise(ExampleTimeout, "example ran longer than #{seconds.round}s (#{EXAMPLE_TIMEOUT_ENV})")
  end
end

SyrusStallDump.install
