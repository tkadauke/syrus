# Declared Problems for failures whose structure is known where they happen.
#
# RunFailureClassifier reads free text -- agent output, diagnostics, recent
# job logs -- when nothing better is available, and that reading has been
# wrong in both directions: a deterministic native-extension build failure
# read as a transient provider blip because a backtrace frame said
# "Bundler::Settings#temporary", and a gem named `timeout` in a `bundle
# install` log read as a timed-out operation.
#
# The code that ran the command knows its exit status and has its output in
# hand, so it decides there, and declares the answer as a Problem code that
# the classifier returns before it reads any text. Each submodule parses one
# well-understood kind of output:
#
#   FailureProblems::Prepare    -- a dependency-install command's output tail
#   FailureProblems::Git        -- a GitRunner::GitError (command, exit, stderr)
#   FailureProblems::GithubApi  -- an Octokit error (HTTP status, class)
#   FailureProblems::Workspace  -- an ENOENT on the workflow workspace root
#   FailureProblems::Database   -- a StatementInvalid's driver error number
#
# Each submodule extends FailureProblems::SourceParser: it is the only place
# text may be matched, and a Problem decided from text carries provenance
# :text_fallback (structured when an exit status, class or vendor field decided
# it).
#
# Every function returns a Problem, or nil when the evidence is not specific
# enough to commit to an answer; nil means "fall back to inference", never
# "this is fine".
module FailureProblems
  module_function

  # The Problem an exception that escaped a step represents, when its
  # structure says so. Used by CaptureRunDiagnostic for exceptions that are
  # not StepFailed, and by StepFailed for its `cause` -- a step that rescues a
  # GitError or an Octokit error and re-raises it as a generic StepFailed
  # still declares what the underlying failure was.
  #
  # Wrappers that are not StepFailed (ImmutableSourceCheckout's
  # InfrastructureStateError wraps the GitError of a failed snapshot fetch)
  # are looked through to their cause, a few levels deep at most.
  MAX_CAUSE_DEPTH = 3

  def for_exception(exception, depth: 0)
    return nil if exception.nil? || depth > MAX_CAUSE_DEPTH

    # An error that carries its own declaration (WorkflowWorkspace::RecloneRefused)
    # says so before any parsing of its output.
    return exception.declared_problem if exception.respond_to?(:declared_problem)

    case exception
    when GitRunner::GitError then Git.for(exception)
    when Octokit::Error then GithubApi.for(exception)
    when *GithubApi::CONNECTION_ERRORS then GithubApi.for_connection(exception)
    when Errno::ENOENT then Workspace.for_enoent(exception)
    when NameError, KeyError, ActiveModel::UnknownAttributeError
      declare(:syrus_defect, { exception_class: exception.class.name })
    when ActiveRecord::StatementInvalid then Database.for(exception)
    else for_exception(exception.cause, depth: depth + 1)
    end
  rescue StandardError => e
    # Describing a failure must never become a second failure.
    Rails.logger.warn("[FailureProblems] could not describe #{exception.class}: #{e.class}: #{e.message}")
    nil
  end

  # `provenance` says how the code was found: :structured unless the adapter
  # had only text to read, in which case it must say :text_fallback.
  def declare(code, evidence = {}, provenance: :structured)
    Problem.resolve(code, evidence: evidence.compact, provenance: provenance)
  end
end
