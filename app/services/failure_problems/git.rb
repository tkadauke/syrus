module FailureProblems
  # Classifies one failed git command from its own output (GitRunner::GitError
  # carries the redacted command, exit status and merged stdout/stderr).
  #
  # Deterministic answers are checked first: a rejected push, a conflict, an
  # authentication refusal or a missing ref is a statement about the
  # repository or the request, and retrying it only repeats the answer. Only
  # then is the output read for transport noise (GitTransportErrors, which the
  # workspace clone fallback shares). A failure that matches neither returns
  # nil -- a git command failing for a reason its output does not name is
  # exactly the opaque case the classifier's inference is for.
  #
  # git reports these only as text, so a kind parsed from output is text_fallback;
  # a kind the raising site declared is structured.
  module Git
    extend FailureProblems::SourceParser
    module_function

    # Git's own refusal to record a commit/amend that would change nothing.
    EMPTY_COMMIT_PATTERN = /would make it empty|nothing to commit|no changes added to commit/i

    CONFLICT_PATTERN = /^CONFLICT \(|Merge conflict in |error: could not apply |\bneeds merge\b|unmerged files|Resolve all conflicts manually|after resolving the conflicts/i

    AUTH_PATTERN = /Authentication failed|could not read Username|Permission denied \(publickey\)|Permission to \S+ denied|remote: Permission denied|Repository not found|The requested URL returned error: 40[13]\b|Invalid username or (?:password|token)|terminal prompts disabled/i

    MISSING_REF_PATTERN = /couldn't find remote ref (\S+)|remote ref does not exist|fatal: invalid refspec '([^']+)'|unknown revision or path not in the working tree|fatal: bad revision '([^']+)'|fatal: Not a valid object name:? '?([^'\s]+)|fatal: ambiguous argument '([^']+)'|pathspec '([^']+)' did not match any file|Remote branch (\S+) not found|fatal: no such ref|src refspec (\S+) does not match any/i

    # The kinds a failed git command can declare. GitError carries one, decided
    # once where the command ran; every consumer reads it and never the output.
    KINDS = %i[push_rejected empty_commit conflict auth_denied missing_ref transport_transient unknown].freeze

    # The one place a failed command's output is read. Deterministic answers
    # come first (see the module comment); nothing else may re-derive them.
    def kind_for(output)
      output = output.to_s
      return :push_rejected if push_rejected?(output)
      return :empty_commit if empty_commit_output?(output)
      return :conflict if output.match?(CONFLICT_PATTERN)
      return :auth_denied if output.match?(AUTH_PATTERN)
      return :missing_ref if output.match?(MISSING_REF_PATTERN)
      return :transport_transient if GitTransportErrors.transient?(output)

      :unknown
    end

    def for(error)
      output = error.output.to_s
      command = Array(error.command).join(" ")
      base = { git_command: command.truncate(200), exit_status: error.exit_status }
      kind = error.kind
      # A kind the command's own site assigned (rather than the output parse)
      # is structured; the parsed ones are text_fallback.
      provenance = error.kind_source == :declared ? :structured : :text_fallback

      case kind
      when :push_rejected then FailureProblems.declare(:branch_diverged, base.merge(push_rejected: true), provenance: provenance)
      when :empty_commit then FailureProblems.declare(:empty_commit, base, provenance: provenance)
      when :conflict then FailureProblems.declare(:git_conflict, base, provenance: provenance)
      when :auth_denied then FailureProblems.declare(:git_auth_denied, base, provenance: provenance)
      when :missing_ref
        ref = output.match(MISSING_REF_PATTERN)&.captures&.compact&.first
        FailureProblems.declare(:git_ref_missing, base.merge(ref: ref), provenance: provenance)
      when :transport_transient
        FailureProblems.declare(:git_transport_transient, base.merge(transport_error: transport_line(output)), provenance: provenance)
      end
    end

    def empty_commit_output?(output)
      output.to_s.match?(EMPTY_COMMIT_PATTERN)
    end

    def auth_denied_output?(output)
      output.to_s.match?(AUTH_PATTERN)
    end

    # The same parenthesized rejection reasons Steps::Base#push_rejected?
    # reads: a lease or fast-forward refusal, never a server failure.
    def push_rejected?(output)
      output.match?(Steps::Base::PUSH_REJECTED_PATTERN)
    end

    def transport_line(output)
      output.lines.map(&:strip).find { |line| GitTransportErrors.transient?(line) }&.truncate(200)
    end
  end
end
