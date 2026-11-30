require "digest"

# Decides when a timed-out required grader stops being "infrastructure".
#
# A grader that is killed at its time limit reached no verdict, so
# Steps::GraderCollect treats the round as transient and the grade loop
# regrades the same tree without spending a repair turn. That is right once:
# host pressure, a slow worker or a noisy neighbour can push one attempt past
# the limit. It is wrong when the grader times out *every* time on the same
# tree with the same selection -- the timeout is then a property of the work
# (one spec file too slow for the focused budget, say), every unchanged regrade
# times out identically, and the loop burns its whole iteration budget before
# failing as an infrastructure problem nobody but an operator can act on.
#
# So a timeout is transient only until it repeats. When the same grader has
# already timed out on the same tree and selection in this loop, the timeout
# is deterministic: it becomes a measured failure (`grader_timeout_repeated`)
# and the loop's repair agent gets the iteration, with the timeout guidance of
# Prompts::GradeFailureFeedback. It never passes a grader; it only stops
# regrading an unchanged tree that has already answered the same way.
#
# A repair that was handed such a timeout and still left the grader timing
# out is escalated again at once (it changed the tree, but the grader is no
# closer to finishing). GraderLoopProgress gives every escalated timeout of a
# grader the same failing identity, so that second round repeats the first
# and the loop stops as a measured no-progress failure instead of cycling.
class GraderTimeoutEscalation
  # Timed-out attempts of one grader on one tree and selection before the
  # timeout counts as deterministic: one unchanged regrade absorbs a slow host.
  THRESHOLD = 2
  PROBLEM_CODE = "grader_timeout_repeated".freeze
  DETAIL_KEY = "repeated_timeout".freeze
  ARTIFACT_KEY = "grader_timeout_escalations".freeze

  def self.escalated?(grader_step)
    grader_step.details.to_h[DETAIL_KEY].present?
  end

  # A stable identity for an escalated timeout, so a loop whose repair keeps
  # timing out the same grader is recognised as repeating itself even though
  # the tree, the log tail and the duration differ from round to round.
  def self.failing_identity(grader_step)
    name = grader_step.details.to_h["name"].presence || "grader:#{grader_step.id}"
    [ name, "timed_out" ].join("\0")
  end

  def initialize(collect_step:)
    @collect_step = collect_step
  end

  # The subset of `graders` (already known to have failed without a verdict)
  # whose timeout has repeated, each paired with the evidence for it.
  def repeated(graders)
    return [] if collect_step.loop_id.blank?

    graders.filter_map do |grader|
      evidence = repetition_evidence(grader)
      [ grader, evidence ] if evidence
    end
  end

  # Stamps each repeated timeout on its grader Step (GraderLoopProgress and
  # the repair prompt read it there) and on the Workflow for the operator.
  def escalate!(repeated)
    return [] if repeated.empty?

    workflow = collect_step.workflow
    entries = repeated.map do |grader, evidence|
      grader.update!(details: grader.details.to_h.merge(DETAIL_KEY => evidence))
      evidence.merge("step_id" => grader.id, "grader_name" => grader.details.to_h["name"])
    end
    # A re-run collect of the same iteration replaces its own entries.
    step_ids = entries.pluck("step_id")
    kept = Array(workflow.artifact(ARTIFACT_KEY)).reject { |entry| step_ids.include?(entry["step_id"]) }
    workflow.set_artifact!(ARTIFACT_KEY, kept + entries)
    entries
  end

  private

  attr_reader :collect_step

  def repetition_evidence(grader)
    return nil unless timed_out?(grader)

    signature = signature_for(grader)
    return nil if signature["tree"].blank?

    prior = prior_attempts(grader)
    previous = prior.first
    return nil unless previous && timed_out?(previous)

    # The repair this loop spent on the timeout did not stop it.
    if self.class.escalated?(previous)
      return evidence(grader, signature, attempts: [ previous ], reason: "repair_did_not_stop_timeout")
    end

    same_tree = prior.take_while { |attempt| timed_out?(attempt) && signature_for(attempt) == signature }
    return nil if same_tree.size + 1 < THRESHOLD

    evidence(grader, signature, attempts: same_tree, reason: "unchanged_regrade_timed_out_again")
  end

  def evidence(grader, signature, attempts:, reason:)
    details = grader.details.to_h
    {
      "reason" => reason,
      "threshold" => THRESHOLD,
      "timed_out_attempts" => attempts.size + 1,
      "iteration" => collect_step.iteration,
      "prior_step_ids" => attempts.map(&:id),
      "tree" => signature["tree"],
      "selection" => signature["selection"],
      "configured_timeout_s" => details["configured_timeout_s"] || details["timeout_minutes"].to_i.minutes.to_i.presence,
      "observed_duration_s" => details["duration_s"],
      "recorded_at" => Time.current.iso8601
    }.compact
  end

  # The same grader's attempts in the iterations immediately before this one,
  # newest first, stopping at the first iteration it did not run in: only
  # back-to-back attempts are a repetition. Sorted in Ruby, like
  # Workflows::StepPreloader.sorted, to keep large details out of a MySQL sort.
  def prior_attempts(grader)
    name = grader.details.to_h["name"]
    by_iteration = collect_step.workflow.steps
      .where(kind: "grader", loop_id: collect_step.loop_id, iteration: ...collect_step.iteration)
      .where.not(id: grader.id)
      .select { |step| step.details.to_h["name"] == name }
      .group_by(&:iteration)

    (1...collect_step.iteration).reverse_each.lazy
      .map { |iteration| by_iteration[iteration]&.max_by { |step| [ step.position, step.id ] } }
      .take_while(&:present?)
      .to_a
  end

  def timed_out?(grader)
    return false unless grader.failed? || grader.cancelled?

    classification = grader.latest_run&.run_failure_classification&.classification
    Problem::Kind.resolve(classification)&.code == "timeout" ||
      Problem::Kind.resolve(grader.details.to_h["outcome_reason"])&.code == "timeout" ||
      GraderFailureSignal.timeout_like_step?(grader)
  end

  # What was graded, and how: the tree the grader read and the selection it
  # ran. A grader that records no tree cannot be shown to have repeated.
  def signature_for(grader)
    details = grader.details.to_h
    snapshot = details["source_snapshot"].to_h
    fingerprints = details["target_fingerprints"].to_h
    {
      "tree" => snapshot["tree_sha"].presence || snapshot["source_sha"].presence || grader.latest_run&.head_sha.presence,
      "selection" => fingerprints["command_fingerprint"].presence ||
        (details["command"].present? ? Digest::SHA256.hexdigest(details["command"].to_s) : nil),
      "input" => fingerprints["input_fingerprint"].presence
    }
  end
end
