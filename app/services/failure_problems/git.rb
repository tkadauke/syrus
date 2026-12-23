module FailureProblems
  # Declares the Problem for one failed git command from the structured kind
  # GitRunner::GitError carries (GitFailureDiagnosis: exit codes and probes
  # taken when the command failed). Output text -- git's wording, a server's
  # `remote:` lines, a hook's message -- is evidence for the operator and is
  # never read to decide anything. A failure with no structured kind returns
  # nil: a git command failing for a reason nothing established is exactly
  # the opaque case the classifier's inference is for.
  module Git
    extend FailureProblems::SourceParser
    extend FailureProblems::SourceParser
    module_function

    # Git's own refusal to record a commit/amend that would change nothing.
    EMPTY_COMMIT_PATTERN = /would make it empty|nothing to commit|no changes added to commit/i

    AUTH_PATTERN = /Authentication failed|could not read Username|Permission denied \(publickey\)|Permission to \S+ denied|remote: Permission denied|Repository not found|The requested URL returned error: 40[13]\b|Invalid username or (?:password|token)|terminal prompts disabled/i

    def for(error)
      base = { git_command: Array(error.command).join(" ").truncate(200), exit_status: error.exit_status }

      case error.kind
      when :push_rejected then FailureProblems.declare(:branch_diverged, base.merge(push_rejected: true))
      when :conflict then FailureProblems.declare(:git_conflict, base)
      when :auth_denied then FailureProblems.declare(:git_auth_denied, base)
      when :ref_missing then FailureProblems.declare(:git_ref_missing, base.merge(ref: error.missing_ref))
      when :transport_transient
        FailureProblems.declare(:git_transport_transient, base.merge(transport_error: transport_line(error.output)))
      end
    end

    def empty_commit_output?(output)
      output.to_s.match?(EMPTY_COMMIT_PATTERN)
    end

    def auth_denied_output?(output)
      output.to_s.match?(AUTH_PATTERN)
    end

    # The last line git printed, where its "fatal: ..." usually is.
    def transport_line(output)
      output.to_s.lines.map(&:strip).reject(&:empty?).last&.truncate(200)
    end
  end
end
