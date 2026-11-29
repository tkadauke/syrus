# The graders a stacked child's repair grade loop must judge again after
# pr_open's post-rebase validation failed.
#
# pr_open hands a clean replay whose combined tree failed validation to its
# repair branch: stack_base_agent_rebase replays the work again, the grade
# loop (grader_fanout, grader_collect, landing_fix) repairs the combined tree,
# and the trailing pr_open publishes it without validating again -- the
# replayed head already descends from the parent. The grade loop selects its
# graders by the child's own changes, so a grader whose scope none of those
# changes reach is not run, and a tree that failed it would have published.
# The loop therefore always runs the graders the validation did not pass.
#
# The set applies while the repair branch is under way: a validation failure
# was recorded, and a stack_base_agent_rebase replayed the work after it.
class StackBaseValidationRegrade
  REASON = "failed post-rebase validation".freeze

  def self.grader_names(workflow)
    record = workflow.artifact(Steps::PrOpen::StackBaseValidationFailed::ARTIFACT)
    return [] unless record.is_a?(Hash)

    replay = workflow.artifact("stack_base_agent_rebase")
    return [] unless replay.is_a?(Hash)

    detected_at = parse_time(record["detected_at"])
    replayed_at = parse_time(replay["resolved_at"])
    return [] if detected_at.nil? || replayed_at.nil? || replayed_at < detected_at

    Array(record["unverified_graders"]).map(&:to_s).compact_blank.uniq
  end

  def self.parse_time(value)
    Time.iso8601(value.to_s)
  rescue ArgumentError
    nil
  end
  private_class_method :parse_time
end
