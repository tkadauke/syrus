require "rails_helper"

RSpec.describe "serial review panels" do
  let_it_be(:user) { Factories.user(claude_oauth_token: "test", codex_api_key: "test") }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job(repository: repository, user: user, owner_user: user) }
  let(:workflow) { job.workflows.last }
  let(:resolution) do
    ProviderRouting::Resolver::PanelResolution.new(
      members: members, consensus: "majority", on_unavailable: "drop", min_members: 2,
      source_scope: "repository", source_id: repository.id, matched_rule: ProviderRoutingRule.new(id: 44), match_details: {}
    )
  end
  let(:decision) do
    ProviderRouting::AvailabilitySelector::PanelDecision.new(
      members: members,
      available_members: members,
      unavailable_members: [],
      consensus: "majority",
      on_unavailable: "drop",
      min_members: 2,
      disposition: "proceed",
      routing_resolution: resolution
    )
  end
  let(:members) do
    [
      { "provider" => "claude", "model" => "sonnet", "effort_level" => "high", "available" => true },
      { "provider" => "codex", "model" => "gpt-5", "effort_level" => "medium", "available" => true }
    ]
  end

  before do
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(decision)
    allow(ProviderRouting::Resolver).to receive(:rule_configured?).and_return(true)
  end

  def panel_decision(available: members, unavailable: [], disposition: "proceed", min_members: 2, consensus: "majority")
    ProviderRouting::AvailabilitySelector::PanelDecision.new(
      members: available + unavailable,
      available_members: available,
      unavailable_members: unavailable,
      consensus: consensus,
      on_unavailable: disposition == "proceed" ? "drop" : disposition,
      min_members: min_members,
      disposition: disposition,
      routing_resolution: resolution
    )
  end

  it "pins member Runs while admitting the original review as a control step" do
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")

    control_candidate = StepDispatcher.run_provider_candidate_for(review, workflow)
    expect(control_candidate.provider).to eq(workflow.agent_provider)
    expect(review.reload.details["panel_execution"]).to include("panel_id" => "routing-rule-44", "consensus" => "majority")

    member = Step.create!(workflow: workflow, kind: "adversarial_review", position: 101, iteration: 1, loop_id: "review-loop",
      details: { "panel_member" => true, "provider" => "codex", "model" => "gpt-5", "effort_level" => "medium" })
    member_candidate = StepDispatcher.run_provider_candidate_for(member, workflow)
    expect(member_candidate.to_h).to eq(provider: "codex", model: "gpt-5", effort_level: "medium")
  end

  it "uses the admission-time panel decision even if availability changes before execution" do
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")
    StepDispatcher.run_provider_candidate_for(review, workflow)
    hold = panel_decision(available: [], unavailable: members, disposition: "hold")
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(hold)
    expect(StepDispatcher.run_provider_candidate_for(review, workflow).provider).to eq(workflow.agent_provider)
    handler = Steps::AdversarialReview.new(Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind))
    allow(handler).to receive(:review_config).and_return(nil)

    handler.call
    pinned = workflow.steps.where(loop_id: "review-loop").order(:position).select { |step| step.details["panel_member"] }
    expect(pinned.map { |step| step.details["provider"] }).to eq(members.pluck("provider"))
  end

  it "reauthorizes a pinned coworker panel member for every Run" do
    target = { "type" => "coworker", "reference" => "7", "display" => { "name" => "Monica" } }
    member = Step.create!(workflow: workflow, kind: "security_review", position: 101, iteration: 1,
      loop_id: "security-loop", details: { "panel_member" => true, "provider" => "codex",
                                          "model" => "gpt-5", "reviewer_target" => target })
    refreshed = target.merge("record_type" => "Coworkers::Coworker", "record_id" => 7)
    [ "Monica", "Updated name" ].each do |name|
      current = refreshed.merge("display" => { "name" => name })
      allow(ReviewerTargets).to receive(:snapshot).and_return(current)
      candidate = StepDispatcher.run_provider_candidate_for(member, workflow)
      expect(candidate.reviewer_target).to eq(current)
    end
  end

  it "fails closed when a pinned coworker is revoked before a retry" do
    target = { "type" => "coworker", "reference" => "7", "display" => { "name" => "Monica" } }
    member = Step.create!(workflow: workflow, kind: "adversarial_review", position: 101, iteration: 1,
      loop_id: "review-loop", details: { "panel_member" => true, "provider" => "codex",
                                        "reviewer_target" => target })
    allow(ReviewerTargets).to receive(:snapshot).and_raise(ReviewerTargets::TargetUnavailable, "reviewer is paused")

    expect { StepDispatcher.run_provider_candidate_for(member, workflow) }
      .to raise_error(ReviewerTargets::TargetUnavailable)
  end

  it "holds at admission without creating a Run candidate" do
    hold = panel_decision(available: [], unavailable: members, disposition: "hold")
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(hold)
    allow(ProviderRouting::HoldAdmission).to receive(:apply!)
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")

    expect(StepDispatcher.run_provider_candidate_for(review, workflow)).to be_nil
    expect(ProviderRouting::HoldAdmission).to have_received(:apply!).with(workflow: workflow, decision: hold, step: review)
  end

  it "pins a single-member panel to its admitted member without expanding the chain" do
    single = panel_decision(available: [ members.last ], min_members: 1)
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(single)
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")

    expect(StepDispatcher.run_provider_candidate_for(review, workflow).to_h).to eq(
      provider: "codex", model: "gpt-5", effort_level: "medium"
    )
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(panel_decision(available: [], unavailable: members, disposition: "hold"))
    expect(StepDispatcher.run_provider_candidate_for(review, workflow).provider).to eq("codex")
    handler = Steps::AdversarialReview.new(Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind, agent_provider: "codex"))
    workspace = prepared_step_workspace(workflow)
    allow(workspace).to receive(:setup) { throw :review_started }
    allow(handler).to receive(:workspace).and_return(workspace)
    expect { handler.call }.to throw_symbol(:review_started)
    expect(workflow.steps.where(loop_id: "review-loop")).to contain_exactly(review)
  end

  it "fails a panel whose unavailable-member policy is fail" do
    failed = panel_decision(available: [ members.first ], unavailable: [ members.last ], disposition: "fail", min_members: 1)
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(failed)
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")
    StepDispatcher.run_provider_candidate_for(review, workflow)
    handler = Steps::AdversarialReview.new(Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind))

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)
    expect(review.reload.details.fetch("panel_execution")).to include("disposition" => "fail")
  end

  def review_workspace
    implement = workflow.steps.find_by!(kind: "implement")
    implement.update!(state: "succeeded")
    implement.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded",
      step_agent_diff: "diff --git a/example.rb b/example.rb")
    prepared_step_workspace(workflow, base_ref: "origin/main")
  end

  [ false, true ].each do |required|
    it "records an undersized dropped panel as skipped when required is #{required}" do
      dropped = panel_decision(available: [ members.first ], unavailable: [ members.last ], disposition: "drop")
      allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(dropped)
      review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")
      StepDispatcher.run_provider_candidate_for(review, workflow)
      handler = Steps::AdversarialReview.new(Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind))
      allow(handler).to receive(:review_config).and_return(SyrusYml::AdversarialReviewConfig.new(rounds: 1, criteria: [], required: required))
      handler.call
      collect = workflow.steps.find_by!(kind: "review_panel_collect", loop_id: "review-loop")
      collect_handler = Steps::ReviewPanelCollect.new(Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind))

      if required
        expect { collect_handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.problem.code).to eq("review_execution_unavailable")
        }
      else
        expect { collect_handler.call }.not_to raise_error
      end
      expect(workflow.reload.artifact("adversarial_review_iterations").last).to include("aggregate" => true, "verdict" => "skipped")
    end
  end

  it "leaves a non-panel review step and chain unchanged" do
    allow(ProviderRouting::AvailabilitySelector).to receive(:panel).and_return(nil)
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")
    handler = Steps::AdversarialReview.new(Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind))

    workspace = prepared_step_workspace(workflow)
    allow(workspace).to receive(:setup) { throw :review_started }
    allow(handler).to receive(:workspace).and_return(workspace)
    expect { handler.call }.to throw_symbol(:review_started)
    expect(workflow.steps.where(loop_id: "review-loop")).to contain_exactly(review)
  end

  [ 1, 2, 3 ].each do |iteration|
    it "materializes pinned serial members and a collector for round #{iteration}" do
      review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: iteration, loop_id: "review-loop")
      run = Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind)
      handler = Steps::AdversarialReview.new(run)
      allow(handler).to receive(:review_config).and_return(nil)
      StepDispatcher.run_provider_candidate_for(review, workflow)

      handler.call

      steps = workflow.steps.where(loop_id: "review-loop", iteration: iteration).order(:position).to_a
      expect(steps.first).to eq(review)
      expect(steps.last.kind).to eq("review_panel_collect")
      panel = steps[1...-1]
      expect(panel).to all(have_attributes(kind: "adversarial_review"))
      expect(panel.map { |step| step.details["provider"] }).to eq(members.pluck("provider"))
      expect(steps.each_cons(2).all? { |left, right| left.next_step_id == right.id }).to be(true)
      expect(steps.last.details).to include("panel_review_kind" => "adversarial_review", "consensus" => "majority")
    end
  end

  it "moves the continuation's dependency edge from the fanout onto the collector" do
    review = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop")
    continuation = Step.create!(workflow: workflow, kind: "security_review", position: 101, depends_on_ids: [ review.id ])
    review.update!(next_step_id: continuation.id)
    run = Run.create!(job: job, step: review, trigger_kind: workflow.trigger_kind)
    handler = Steps::AdversarialReview.new(run)
    allow(handler).to receive(:review_config).and_return(nil)
    StepDispatcher.run_provider_candidate_for(review, workflow)

    handler.call

    collect = workflow.steps.find_by!(kind: "review_panel_collect", loop_id: "review-loop")
    expect(continuation.reload.depends_on_step_ids).to eq([ collect.id ])
    expect(collect.next_step_id).to eq(continuation.id)
  end

  it "collects member votes as the final aggregate artifact" do
    collect = Step.create!(
      workflow: workflow, kind: "review_panel_collect", position: 100, iteration: 2, loop_id: "review-loop",
      details: { "panel_review_kind" => "security_review", "panel_id" => "routing-rule-44", "consensus" => "majority", "min_members" => 2, "dropped_members" => [] }
    )
    workflow.set_artifact!("security_review_iterations", [
      { "iteration" => 2, "panel_id" => "routing-rule-44", "provider" => "claude", "verdict" => "approved", "critique" => "Clean." },
      { "iteration" => 2, "panel_id" => "routing-rule-44", "provider" => "codex", "verdict" => "needs_work", "critique" => "Minor concern." },
      { "iteration" => 2, "panel_id" => "routing-rule-44", "provider" => "gemini", "verdict" => "approved", "critique" => "Clean." }
    ])

    Steps::ReviewPanelCollect.new(Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind)).call

    aggregate = workflow.reload.artifact("security_review_iterations").last
    expect(aggregate).to include("aggregate" => true, "verdict" => "approved", "consensus" => "majority")
    expect(aggregate["vote_breakdown"]).to include("approved" => 2, "needs_work" => 1, "required_approvals" => 2, "total" => 3)
    expect(aggregate["non_blocking_findings"]).to contain_exactly(include("provider" => "codex", "critique" => "Minor concern."))
  end

  it "collects dedicated coworker votes with the configured consensus" do
    collect = Step.create!(
      workflow: workflow, kind: "review_panel_collect", position: 100, iteration: 1, loop_id: "coworker-loop",
      details: { "panel_review_kind" => "coworker_review", "panel_id" => "routing-rule-44",
                 "consensus" => "unanimous", "min_members" => 2, "dropped_members" => [] }
    )
    workflow.set_artifact!("coworker_review_iterations", [
      { "iteration" => 1, "panel_id" => "routing-rule-44", "provider" => "claude", "verdict" => "approved", "critique" => "Ready." },
      { "iteration" => 1, "panel_id" => "routing-rule-44", "provider" => "codex", "verdict" => "needs_work", "critique" => "Name an owner." }
    ])

    Steps::ReviewPanelCollect.new(Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind)).call

    aggregate = workflow.reload.artifact("coworker_review_iterations").last
    expect(aggregate).to include("aggregate" => true, "verdict" => "needs_work", "consensus" => "unanimous")
  end

  [ false, true ].each do |required|
    it "drops a policy-refused member and lets the remaining approval satisfy a required=#{required} panel" do
      refused = Step.create!(
        workflow: workflow, kind: "adversarial_review", position: 100, iteration: 1, loop_id: "review-loop",
        details: { "panel_member" => true, "panel_id" => "routing-rule-44", "provider" => "codex",
                   "model" => "gpt-5", "on_unavailable" => "drop", "min_members" => 1, "required" => required }
      )
      refused_run = Run.create!(job: job, step: refused, trigger_kind: workflow.trigger_kind, agent_provider: "codex", model: "gpt-5")
      handler = Steps::AdversarialReview.new(refused_run)
      refusal = Steps::Base::StepFailed.new(
        "provider refused the request under its policy", problem_code: :provider_policy_refusal
      )

      allow(handler).to receive(:workspace).and_return(review_workspace)
      allow(ReviewEvidence::Capture).to receive(:call)
      refused_run.update!(prompt: "Review the change")
      allow(handler).to receive(:run_agent).and_raise(refusal)

      expect { handler.call }.to raise_error(Steps::Base::StepSkipped) { |error|
        expect(error.reason).to eq("provider_policy_refusal")
      }

      workflow.reload
      workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "panel_id" => "routing-rule-44", "provider" => "claude", "verdict" => "approved" },
        *workflow.artifact("adversarial_review_iterations")
      ])
      collect = Step.create!(
        workflow: workflow, kind: "review_panel_collect", position: 101, iteration: 1, loop_id: "review-loop",
        details: { "panel_review_kind" => "adversarial_review", "panel_id" => "routing-rule-44",
                   "consensus" => "majority", "min_members" => 1, "dropped_members" => [], "required" => required }
      )

      Steps::ReviewPanelCollect.new(Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind)).call

      aggregate = workflow.reload.artifact("adversarial_review_iterations").last
      expect(aggregate).to include("verdict" => "approved")
      expect(aggregate["vote_breakdown"]).to include("approved" => 1, "skipped" => 1, "counted" => 1)
      expect(workflow.artifact("adversarial_review_iterations").find { |entry| entry["provider"] == "codex" })
        .to include("verdict" => "skipped", "skip_reason" => include("provider_policy_refusal"))
    end
  end

  it "honors an exact-head override without replacing the submitted negative verdict" do
    reviewed_sha = "a" * 40
    vote = {
      "iteration" => 1, "step_id" => 91, "run_id" => 92,
      "panel_id" => "routing-rule-44", "provider" => "codex", "model" => "gpt-5",
      "verdict" => "needs_work", "critique" => "False positive."
    }
    identity = WorkflowOutcomeOverrides::ReviewVerdict.gate_identity(
      review_kind: "security_review", panel_id: "routing-rule-44", vote:
    )
    digest = WorkflowOutcomeOverrides::ReviewVerdict.evidence_digest(vote)
    override = WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: digest },
      job:, workflow:, actor: user, gate_kind: "review", gate_identity: identity,
      candidate_head_sha: reviewed_sha, plan_version: "security-review-v1", evidence_digest: digest,
      channel: "ui", reason: "Confirmed false positive", permission_decision: { "state" => "allow" }
    )
    workflow.set_artifact!("security_review_iterations", [ vote ])
    collect = Step.create!(
      workflow: workflow, kind: "review_panel_collect", position: 100, iteration: 1,
      details: { "panel_review_kind" => "security_review", "panel_id" => "routing-rule-44",
                 "consensus" => "unanimous", "min_members" => 1, "dropped_members" => [],
                 "required" => true, "reviewed_head_sha" => reviewed_sha }
    )

    Steps::ReviewPanelCollect.new(Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind)).call

    aggregate = workflow.reload.artifact("security_review_iterations").last
    expect(aggregate).to include("verdict" => "approved")
    expect(aggregate.fetch("votes").first).to include(
      "verdict" => "needs_work", "original_verdict" => "needs_work",
      "effective_verdict" => "approved", "outcome_override_id" => override.id
    )
    expect(vote).to include("verdict" => "needs_work", "critique" => "False positive.")
    expect(override.reload).to be_consumed
  end

  it "keeps an already-consumed member override when the collector reruns for another member's override" do
    # Regression: two members of a required panel were skipped and the
    # operator overrides them one at a time. The collector rerun after the
    # second override must still count the first member's consumed override;
    # the member vote itself never records it, so the panel could otherwise
    # never reach its minimum.
    reviewed_sha = "d" * 40
    votes = %w[claude codex].each_with_index.map do |provider, index|
      { "iteration" => 1, "step_id" => 191 + index, "run_id" => 291 + index,
        "panel_id" => "routing-rule-44", "provider" => provider, "model" => "m-#{provider}",
        "verdict" => "skipped", "skip_reason" => "provider_policy_refusal", "reviewed_head_sha" => reviewed_sha }
    end
    workflow.set_artifact!("security_review_iterations", votes)
    collect = Step.create!(
      workflow: workflow, kind: "review_panel_collect", position: 100, iteration: 1,
      details: { "panel_review_kind" => "security_review", "panel_id" => "routing-rule-44",
                 "consensus" => "majority", "min_members" => 2, "dropped_members" => [],
                 "required" => true, "reviewed_head_sha" => reviewed_sha }
    )
    record_override = lambda do |vote|
      identity = WorkflowOutcomeOverrides::ReviewVerdict.gate_identity(
        review_kind: "security_review", panel_id: "routing-rule-44", vote:
      )
      digest = WorkflowOutcomeOverrides::ReviewVerdict.evidence_digest(vote)
      WorkflowOutcomeOverride.record!(
        gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                        gate_identity: identity, evidence_digest: digest },
        job:, workflow:, step: collect, actor: user, gate_kind: "reviewer_infrastructure", gate_identity: identity,
        candidate_head_sha: reviewed_sha, prompt_version: "security_review", evidence_digest: digest,
        channel: "ui", reason: "Provider outage", permission_decision: { "state" => "allow" }
      )
    end
    collect_run = -> { Steps::ReviewPanelCollect.new(Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind)).call }

    first = record_override.call(votes.first)
    expect { collect_run.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("review_execution_unavailable")
    }
    expect(first.reload).to be_consumed

    record_override.call(votes.last)
    expect { collect_run.call }.not_to raise_error

    aggregate = workflow.reload.artifact("security_review_iterations").last
    expect(aggregate).to include("verdict" => "approved")
    expect(aggregate.fetch("votes").map { |vote| vote["effective_verdict"] }).to eq(%w[approved approved])
  end

  it "resumes only the same panel member's prior provider session" do
    %w[claude codex].each_with_index do |provider, index|
      step = Step.create!(workflow: workflow, kind: "adversarial_review", position: 100 + index, iteration: 1, loop_id: "review-loop",
        details: { "panel_member" => true, "panel_id" => "routing-rule-44", "provider" => provider })
      prior_run = Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind, state: "succeeded", agent_provider: provider)
      ProviderSession.create!(resumable: prior_run, provider: provider, session_id: "#{provider}-session", transcript_jsonl: "{}\n")
    end
    current = Step.create!(workflow: workflow, kind: "adversarial_review", position: 102, iteration: 2, loop_id: "review-loop",
      details: { "panel_member" => true, "panel_id" => "routing-rule-44", "provider" => "codex" })
    handler = Steps::AdversarialReview.new(Run.create!(job: job, step: current, trigger_kind: workflow.trigger_kind, agent_provider: "codex"))

    handler.run.update!(prompt: "Review the change")
    allow(handler).to receive(:workspace).and_return(review_workspace)
    allow(ReviewEvidence::Capture).to receive(:call)
    allow_any_instance_of(AgentProviders.for("codex")).to receive(:invoke) do |_, resume_session_id:, **|
      throw :session, resume_session_id
    end

    expect { handler.call }.to throw_symbol(:session, "codex-session")
  end

  def repair_prompt
    # The direct Job supplies its own task text, without a GitHub issue.
    job.update!(kind: "direct", issue_number: nil, issue_title: "Repair this change", issue_body: "Fix the validation.")
    implement = workflow.steps.find_by!(kind: "implement")
    handler = Steps::Implement.new(Run.create!(job: job, step: implement, trigger_kind: workflow.trigger_kind))
    allow(handler).to receive(:perform_agentic_change_step) { throw :ready, handler.run.reload.prompt }
    Dir.mktmpdir do |path|
      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, path: Pathname.new(path)))
      catch(:ready) { handler.call }
    end
  end

  it "does not feed minority findings from an approved panel to the repair agent" do
    workflow.set_artifact!("adversarial_review_iterations", [
      { "iteration" => 1, "panel_id" => "routing-rule-44", "provider" => "codex", "verdict" => "needs_work", "critique" => "Minor concern." },
      { "iteration" => 1, "panel_id" => "routing-rule-44", "aggregate" => true, "verdict" => "approved" }
    ])
    prompt = repair_prompt
    expect(prompt).to include("Fix the validation.")
    expect(prompt).not_to include("Minor concern.")
  end

  it "feeds a dedicated coworker needs-work verdict to the repair agent" do
    workflow.set_artifact!("coworker_review_iterations", [
      { "iteration" => 1, "verdict" => "needs_work", "critique" => "Assign rollout ownership." }
    ])
    expect(repair_prompt)
      .to include("Assign rollout ownership.")
  end
end
