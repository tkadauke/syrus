class RecoveryDecision
  Decision = Data.define(:kind, :outcome, :headline, :recommended_action, :mode, :explanation, :guidance, :evidence) do
    def as_json(*)
      { kind:, outcome:, headline:, recommended_action:, mode:, explanation:, guidance:, evidence: }.compact
    end
  end

  def self.for(job:, workflow: nil)
    selected = Recovery::WorkflowSelection.for(job, workflow:)
    if selected&.failed?
      availability = Repairs::Availability.new(job, workflow: selected)
      if availability.close_no_change.available?
        code = availability.no_change_code
        operation = job.runaway_protection.present? ? :abandon : :close_no_change
        return Decision.new(
          kind: code, outcome: "operator_needed", headline: I18n.t("repairs.#{operation}.label"),
          recommended_action: Recovery::Plan::ACTIONS.fetch(operation), mode: "closure",
          explanation: I18n.t("repairs.#{operation}.detail"), guidance: nil,
          evidence: { source_workflow_id: selected.id, failure_classification: code }
        )
      end
    end
    new(selected ? Recovery::Plan.for(selected) : nil).decision
  end

  def initialize(plan) = @plan = plan

  def decision
    return no_workflow unless @plan

    Decision.new(
      kind: @plan.kind, outcome:, headline: @plan.headline,
      recommended_action: @plan.recommended_action, mode: @plan.mode,
      explanation: @plan.explanation, guidance:, evidence: @plan.evidence
    )
  end

  private

  def outcome
    return "operator_needed" if @plan.operator_only?
    return "interrupted" if @plan.recommended_action.in?(%w[resume answer_question])
    return "no_verdict" if @plan.recommended_action.in?(%w[rerun_unchanged retry_fresh_session wait])
    return "restart_required" if @plan.recommended_action == "fresh_implementation"

    "measured_failure"
  end

  def guidance = @plan.guidance == :none ? nil : @plan.guidance.to_s

  def no_workflow
    Decision.new(
      kind: "undeclared", outcome: "operator_needed", headline: "Operator decision needed",
      recommended_action: "operator_only", mode: "operator_only",
      explanation: "No failed, blocked, or cancelled workflow is available to recover.",
      guidance: "required", evidence: {}
    )
  end
end
