module BrowserWorkflowSteps
  # Preserve order and multiplicity, including the absence of unconfigured
  # reviews and graders. Other contributors may insert independent steps.
  def expect_workflow_steps(workflow, expected)
    optional = %w[adversarial_review visual_review format generate grader_fanout grader_collect coding_handoff_fix review_plan]
    kinds = workflow.steps.order(:position).pluck(:kind)
    expect(kinds.select { |kind| expected.include?(kind) || optional.include?(kind) }).to eq(expected)
  end
end
