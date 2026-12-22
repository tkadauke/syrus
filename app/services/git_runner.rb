class GitRunner
  class BranchOwnershipError < StandardError; end

  # Redacts tokens out of any string that contains a
  # `https://x-access-token:TOKEN@github.com/...` URL — the form
  # WorkflowWorkspace + push/fetch helpers pass when they need
  # authenticated git.
  # Applied to:
  #   - argv stored on GitError (so the exception message is clean
  #     when it bubbles into JobLog / Solid Queue's failed_executions)
  #   - every line streamed to log_sink + captured into `output`
  #     (git prints the full URL in some network-error messages,
  #     e.g. "fatal: unable to access 'https://x-access-token:T@…'")
  DARWIN_TEMP_DIR_WARNING_PATTERN =
    /\Agit: warning: confstr\(\) failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using \/tmp instead\s*\z/.freeze

  # Wall-clock ceiling for any git operation. Network-bound clones /
  # fetches against very large repos can be slow; 10 minutes covers
  # the realistic upper end. ProcessRunner's aliveness probe still
  # catches the "git process died, child held the pipe" case faster.
  DEFAULT_TIMEOUT = 10.minutes
  OUTPUT_TAIL_BYTES = 1.megabyte
  REMOTE_NETWORK_SUBCOMMANDS = %w[clone fetch pull push ls-remote].freeze

  def self.redact(text)
    CommandRedactor.redact(text)
  end

  def self.utf8(text)
    CommandRedactor.utf8(text)
  end

  def self.ignorable_output_line?(line)
    line.to_s.match?(DARWIN_TEMP_DIR_WARNING_PATTERN)
  end

  class GitError < StandardError
    attr_reader :command, :exit_status, :output, :kind, :missing_ref

    OUTPUT_TAIL_LIMIT = 1500 # chars; enough to surface git's "fatal: ..." line(s)

    # `kind` is what GitFailureDiagnosis established from exit codes and
    # probes when the command failed (see its header for the vocabulary).
    # It is nil for a failure with no structured signal; nothing may infer
    # one from #output, which carries whatever git and the server printed.
    def initialize(command, exit_status, output, kind: nil, missing_ref: nil)
      @command = command.map { |a| GitRunner.redact(a) }
      @exit_status = exit_status
      @output = GitRunner.redact(output)
      @kind = kind&.to_sym
      @missing_ref = missing_ref
      super(build_message)
    end

    def transient? = kind == :transport_transient
    def clone_checkout_failed? = kind == :checkout_failed

    private

    # Surface the last chunk of git's stdout+stderr in the message so
    # `e.message` (what RunJob's rescue logs) actually tells you what
    # went wrong, instead of "git diff main...HEAD exited 128" with no
    # context. Tail rather than head — git's "fatal: ..." line is
    # typically the last thing emitted.
    def build_message
      base = "git #{@command.join(' ')} exited #{@exit_status}"
      tail = @output.to_s.strip
      return base if tail.empty?
      tail = "...#{tail.last(OUTPUT_TAIL_LIMIT)}" if tail.length > OUTPUT_TAIL_LIMIT
      "#{base}\n#{tail}"
    end
  end

  # The last `limit` bytes of a command's merged output, kept without
  # re-copying the retained tail on every line. The buffer may grow to twice
  # the limit before it is cut back to the limit, so each byte is copied a
  # bounded number of times however many lines the command prints.
  class OutputTail
    attr_reader :compactions

    def initialize(limit)
      @limit = Integer(limit)
      @buffer = +""
      @compactions = 0
    end

    def <<(chunk)
      @buffer << chunk
      compact! if @buffer.bytesize > @limit * 2
      self
    end

    def to_s
      compact! if @buffer.bytesize > @limit
      @buffer
    end

    private

    def compact!
      @buffer = @buffer.safe_byteslice(-@limit, @limit)
      @compactions += 1
    end
  end

  # log_sink: a callable that receives each output line (stdout+stderr merged).
  # Defaults to a no-op so unit tests don't need to wire one up.
  def initialize(log_sink: ->(_line) { }, env: {}, workflow: nil)
    @log_sink = log_sink
    @env = env
    @workflow = workflow
  end

  # run("clone", "--bare", url, dest, chdir: nil)
  # Per-call env is merged with the instance env (per-call wins).
  # Useful for one-shot flags like GIT_TERMINAL_PROMPT=0 that you
  # only want on git operations that talk to a remote.
  # The object a ref points at, read from `git ls-remote` output. #run
  # returns stderr merged with stdout, so a credential helper or proxy
  # warning ("fatal: ...", "warning: redirecting ...") can come first; only
  # a "<sha>\t<ref>" line naming exactly the asked ref counts. Nil when absent.
  def self.remote_ref_sha(output, ref)
    output.to_s.lines.filter_map do |line|
      sha, name = line.strip.split(/\s+/, 2)
      sha.presence if name == ref.to_s
    end.first
  end

  # Prepended to every git invocation. ProcessRunner starts git with a
  # cleared environment, so neither HOME's ~/.gitconfig nor a worker's
  # GIT_CONFIG_* overrides apply. On macOS, Xcode's system gitconfig then
  # enables the osxkeychain helper, which tries to store the token from
  # every authenticated URL, fails for a service account, and prints
  # "fatal: failed to store: ..." into the merged output of a command that
  # succeeded. Syrus authenticates with URL tokens or extra headers, never
  # a helper, so the helper list is always reset to empty.
  CREDENTIAL_HELPER_RESET = [ "-c", "credential.helper=" ].freeze

  def self.command(args)
    [ "git", *CREDENTIAL_HELPER_RESET, *args.map(&:to_s) ]
  end

  def run(*args, chdir: nil, env: {}, timeout: DEFAULT_TIMEOUT, workflow: nil, stdin_data: nil)
    cmd = self.class.command(args)
    output = OutputTail.new(OUTPUT_TAIL_BYTES)
    log_sink = @log_sink
    current_run = Thread.current[:syrus_current_run]
    process_workflow = workflow || @workflow || current_run&.workflow

    # Route through ProcessRunner so the aliveness probe, kill switch,
    # SpawnedProcess registration, and heartbeat all apply to git ops
    # too — same coverage as agent and grader subprocesses. Without
    # this, a wedged `git fetch` would hold a worker thread silently.
    output_handler = ->(raw_line) do
      line = self.class.redact(raw_line)
      next if self.class.ignorable_output_line?(line)

      output << line
      log_sink.call(line)
    end

    dest_preexisting = clone_destination_present?(args, chdir)

    result = ProcessRunner.new(
      env: @env.merge(env),
      command: cmd,
      mounts: ProcessRunner.mounts(chdir || Dir.pwd),
      network: network_profile_for(args),
      timeout: timeout.to_i,
      stdin_data: stdin_data,
      kind: "git",
      run: current_run,
      workflow: process_workflow,
      on_output_line: output_handler,
      on_output_line_fragment: output_handler
    ).run

    unless result.success?
      status = result.exit_status || -1
      diagnosis = GitFailureDiagnosis.call(
        git: self, args: args, exit_status: status, chdir: chdir,
        env: @env.merge(env), dest_preexisting: dest_preexisting
      )
      raise GitError.new(args, status, output.to_s, kind: diagnosis.kind, missing_ref: diagnosis.missing_ref)
    end

    record_branch_publication(args, chdir: chdir, workflow: process_workflow)
    output.to_s
  end

  # Every branch push goes through here, so this is the one place that can
  # remember all the branch heads Syrus published, whichever step pushed
  # them. Best effort: the push already succeeded, and losing the record only
  # means a later divergence is surfaced to the operator as before.
  def record_branch_publication(args, chdir:, workflow:)
    BranchPublication.record_push!(
      args, chdir: chdir, workflow: workflow,
      resolve: ->(rev, dir) { self.class.new.run("rev-parse", "#{rev}^{commit}", chdir: dir).strip }
    )
  rescue StandardError => e
    Rails.logger.warn("[GitRunner] could not record branch publication: #{e.class}: #{e.message}")
  end

  # Raw, separately captured stdout/stderr for callers where a non-zero status
  # is part of the command contract (for example `diff --no-index`) or stdout
  # may be binary. Unlike #run, this does not raise GitError.
  def capture(*args, chdir: nil, env: {}, timeout: DEFAULT_TIMEOUT, workflow: nil, stdin_data: nil, limit: 1.megabyte)
    current_run = Thread.current[:syrus_current_run]
    process_workflow = workflow || @workflow || current_run&.workflow
    ProcessRunner.new(
      env: @env.merge(env), command: self.class.command(args),
      mounts: ProcessRunner.mounts(chdir || Dir.pwd), network: network_profile_for(args),
      timeout: timeout.to_i, stdin_data: stdin_data, kind: "git",
      run: current_run, workflow: process_workflow
    ).capture(limit: limit)
  end

  # Sets the local commit author for the checkout at `chdir`. `identity` is any
  # object responding to #git_name / #git_email (e.g. BotIdentity). Centralizes
  # the two `git config --local user.*` calls the git services each repeated.
  def configure_author(identity, chdir:)
    run("config", "--local", "user.name", identity.git_name, chdir: chdir)
    run("config", "--local", "user.email", identity.git_email, chdir: chdir)
  end

  # Publish HEAD only when the checkout is still on the branch its caller owns.
  # Keeping the branch check and the explicit destination ref together prevents
  # a workspace that was switched behind Syrus's back from updating that ref.
  def push_owned_branch(remote, branch:, default_branch:, chdir:, env: {})
    expected = branch.to_s
    raise BranchOwnershipError, "refusing to push: the owning branch is not set" if expected.blank?
    if expected == default_branch.to_s
      raise BranchOwnershipError, "refusing to push: the default branch is never an owned workspace branch"
    end

    current = run("branch", "--show-current", chdir: chdir).strip
    unless current == expected
      actual = current.presence || "detached HEAD"
      raise BranchOwnershipError,
            "refusing to push #{actual}: this workspace owns only #{expected}"
    end

    run("push", remote, "HEAD:refs/heads/#{expected}", chdir: chdir, env: env)
  end

  private

  # Whether `clone`'s destination already held a repository before the command
  # ran, so a surviving checkout afterwards can be attributed to the clone.
  def clone_destination_present?(args, chdir)
    return false unless args.first.to_s == "clone" && args.last.present?

    File.exist?(File.join(File.expand_path(args.last.to_s, chdir&.to_s || Dir.pwd), ".git"))
  end

  def network_profile_for(args)
    REMOTE_NETWORK_SUBCOMMANDS.include?(args.first.to_s) ? "git_fetch" : "grader"
  end
end
