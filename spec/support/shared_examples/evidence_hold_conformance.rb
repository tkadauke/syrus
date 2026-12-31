# Replays formal/fixtures/evidence_hold.json (formal/SyrusModel/Oracle/BackfillO.lean)
# on a Job, through the real entry points, and compares every event's outcome
# and the Job's state after it with the model's answer:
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
# Traces share their prefixes: the 2401 four-event traces start with one of
# 343 three-event prefixes, 49 two-event ones and 7 first events. Each prefix
# is replayed once, in the before_all of a group of its own that is rolled
# back after the group, and each example replays its trace's last event on
# top of its prefix. Every trace sharing a prefix has the model's same answer
# for it, so an example still compares every event of its trace.
#
# The including spec is a request spec and defines `user` and
# `approvable_job` (an implemented Job with a PR and clean mergeability on a
# repository with auto-merge, which nothing but the hold blocks from landing).
# The Job is built in before_all, so `user` and what `approvable_job` reads
# are let_it_be values, not lets.
RSpec.shared_examples "evidence hold conformance" do |cases, full_fixture: true, part: 1, of: 1|
  raise ArgumentError, "invalid replay partition" unless (1..of).cover?(part)

  before do
    stub_evidence_hold_boundaries
    sign_in_as(user)
  end

  def stub_evidence_hold_boundaries
    allow(LandingQueueProcessor).to receive(:try_land!)
    allow(Job::ApprovalPropagator).to receive(:approve).and_return(Struct.new(:message).new(nil))
  end

  if full_fixture
    it "covers every trace of four events and the leftover-override traces" do
      events = cases.map { |c| c.fetch("events") }
      expect(events.count { |e| e.size == 4 }).to eq(7**4)
      expect(events.count { |e| e.size == 8 }).to eq(7**2)
      expect(events.flatten.uniq)
        .to match_array(%w[raise dismiss rule_approve person_approve override land fail_landing])
    end

    it "replays on a Job built longer ago than mergeability stays fresh as on a new one" do
      events = %w[person_approve land]
      trace = cases.find { |c| c.fetch("events").first(events.size) == events }

      travel LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY + 1.second
      expect(events.map { |event| evidence_hold_step(event) }).to eq(trace.fetch("steps").first(events.size))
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

  # One event on the shared Job: its outcome and the Job's state after it.
  # The Job outlives LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY, after
  # which a landing waits for GitHub to check mergeability again, so its
  # clean check is kept as recent as on a Job built for one trace.
  def evidence_hold_step(event)
    Job.where(id: @evidence_hold_job_id).where.not(mergeability_checked_at: nil)
       .update_all(mergeability_checked_at: Time.current)
    job = Job.find(@evidence_hold_job_id)
    step = Step.find(@evidence_hold_grader_step_id)
    { "event" => event, "outcome" => evidence_hold_event(event, job, step) }.merge(evidence_hold_state(job))
  end

  before_all do
    job = approvable_job
    @evidence_hold_job_id = job.id
    @evidence_hold_grader_step_id = evidence_hold_grader_step(job).id
    @evidence_hold_replayed = []
  end

  replay = lambda do |group, traces, depth|
    traces.group_by { |trace| trace.fetch("events")[depth] }.each do |event, branch|
      complete, longer = branch.partition { |trace| trace.fetch("events").size == depth + 1 }
      complete.each do |trace|
        group.it "replays #{trace.fetch('events').join(', ')} as the model does" do
          expect(@evidence_hold_replayed + [ evidence_hold_step(event) ]).to eq(trace.fetch("steps"))
        end
      end
      next if longer.empty?

      group.context "after #{event}" do
        before_all do
          # Outside an example, rspec-mocks needs a scope of its own.
          RSpec::Mocks.with_temporary_scope do
            stub_evidence_hold_boundaries
            sign_in_as(user)
            @evidence_hold_replayed += [ evidence_hold_step(event) ]
          end
        end

        replay.call(self, longer, depth + 1)
      end
    end
  end

  # A part replays whole subtrees, so no two parts replay the same prefix.
  subtrees = cases.group_by { |trace| trace.fetch("events").first(2) }.values
  replay.call(self, subtrees.select.with_index { |_, index| index % of == part - 1 }.flatten(1), 0)
end
