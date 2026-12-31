# Replays formal/fixtures/evidence_hold.json (formal/SyrusModel/Oracle/BackfillO.lean)
# on one Job per trace, through the real entry points, and compares every
# event's outcome and the Job's state after it with the model's answer:
#
#   raise           WorkflowWarnings.record! with the visual review's warning
#                   kind, as the visual review step records it.
#   dismiss         POST .../workflow_warnings/:id/dismiss for every pending
#                   holding warning (the model's dismiss clears them all).
#   rule_approve    the including spec's `rule_approve(job, grader_step)`: a
#                   rule-approval entry point, returning "approved" or its
#                   decline reason.
#   person_approve  POST .../approve as the Job's owner.
#   override        POST .../override_landing_blocker for
#                   evidence_warning_pending.
#   land            a landing queue tick, LandingQueueProcessor.call
#                   (blockage_for, consuming a matching override).
#   fail_landing    the landing Workflow fails with a transient GitHub error
#                   (Workflow#fail!, whose lifecycle hook hands the Job to
#                   LandingFailureHandler, which defers it: back to approved).
#
# Every approval also tries to land inline (LandingQueueProcessor.try_land!);
# that is stubbed, so a landing happens only where the trace says `land`,
# through the same blockage decision. The person approval's GitHub review
# (Job::ApprovalPropagator) is an external service and is stubbed.
#
# The including spec is a request spec and defines `user` and
# `approvable_job` (an implemented Job with a PR and clean mergeability on a
# repository with auto-merge, which nothing but the hold blocks from landing).
RSpec.shared_examples "evidence hold conformance" do |cases, full_fixture: true, part: 1, of: 1|
  raise ArgumentError, "invalid replay partition" unless (1..of).cover?(part)

  before do
    allow(LandingQueueProcessor).to receive(:try_land!)
    allow(Job::ApprovalPropagator).to receive(:approve).and_return(Struct.new(:message).new(nil))
    sign_in_as(user)
  end

  if full_fixture
    it "covers every trace of four events and the leftover-override traces" do
      events = cases.map { |c| c.fetch("events") }
      expect(events.count { |e| e.size == 4 }).to eq(7**4)
      expect(events.count { |e| e.size == 8 }).to eq(7**2)
      expect(events.flatten.uniq)
        .to match_array(%w[raise dismiss rule_approve person_approve override land fail_landing])
    end
  end

  # A graded, finished Workflow on the Job: what the grader-success rule
  # reads, and where the visual review's warning is recorded.
  def evidence_hold_grader_step(job)
    workflow = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: job.agent_provider, state: "succeeded")
    step = Step.create!(workflow: workflow, kind: "grade", state: "succeeded", position: 0)
    Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind, agent_provider: job.agent_provider, state: "succeeded")
    workflow.set_artifact!("grade_plan_source", ".syrus.yml")
    workflow.set_artifact!("grade_plan_repo_committed", true)
    step
  end

  def evidence_hold_event(event, job, step)
    case event
    when "raise"
      WorkflowWarnings.record!(
        workflow: step.workflow, step: step, kind: VisualReviewEvidenceGuard::WARNING_KIND, severity: "medium",
        title: "Visual review completed with blocked evidence: no screenshots",
        evidence: { "reason" => "no screenshots", "verdict" => "approved", "step_id" => step.id }
      )
      "raised"
    when "dismiss"
      warnings = job.workflow_warnings.pending.where(kind: WorkflowWarning::HOLDS_AUTOMATION_KINDS).to_a
      warnings.each do |warning|
        post "/api/v1/app/jobs/#{job.id}/workflow_warnings/#{warning.id}/dismiss", as: :json
        expect(response).to have_http_status(:ok)
      end
      warnings.any? ? "dismissed" : "nothing_pending"
    when "rule_approve"
      outcome = rule_approve(job.reload, step)
      # Approval paths' decline reasons for a Job no longer implemented.
      %w[job_not_approvable not_approvable not_implemented].include?(outcome) ? "not_approvable" : outcome
    when "person_approve"
      was_implemented = job.reload.implemented?
      post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: job.entity_revision }, as: :json
      response.successful? && was_implemented && job.reload.approved? ? "approved" : "not_approvable"
    when "override"
      post "/api/v1/app/jobs/#{job.id}/override_landing_blocker",
           params: { blocker_key: "evidence_warning_pending", reason: "Looked at the review." }, as: :json
      response.successful? ? "granted" : "refused"
    when "land"
      return "already_landing" if job.reload.landing?

      was_approved = job.approved?
      LandingQueueProcessor.call
      if job.reload.landing? then "landed"
      elsif was_approved then job.landing_queue_blocked_reason.to_h["key"].to_s
      else "not_approved"
      end
    when "fail_landing"
      return "not_landing" unless job.reload.landing?

      landing = job.workflows.where(trigger_kind: WorkDefinitions.landing_workflow_kinds).reorder(id: :desc).first
      landing.update!(failure_reason: "Octokit::BadGateway: 502 Bad Gateway")
      # The handler reads the structured code, never the reason text.
      landing.set_artifact!(Workflows::AutoMerge::LANDING_FAILURE_CODE_ARTIFACT, LandingFailureCode::TRANSIENT_BLOCKER)
      landing.fail!
      job.reload.approved? ? "deferred" : "failed_to_#{job.state}"
    end
  end

  def evidence_hold_state(job)
    job.reload
    approved = case job.approved_via
    when nil then "none"
    when "auto_rule" then "rule"
    else "person"
    end
    { "approved" => approved, "pending" => WorkflowWarning.holds_automation?(job), "landed" => job.landing? }
  end

  cases.each_with_index do |example, index|
    next unless index % of == part - 1

    events = example.fetch("events")

    it "replays #{events.join(', ')} as the model does" do
      job = approvable_job
      step = evidence_hold_grader_step(job)
      actual = events.map do |event|
        { "event" => event, "outcome" => evidence_hold_event(event, job, step) }.merge(evidence_hold_state(job))
      end

      expect(actual).to eq(example.fetch("steps"))
    end
  end
end
