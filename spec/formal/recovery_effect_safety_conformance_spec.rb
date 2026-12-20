require "rails_helper"

# The fixture is the complete small domain of recovery semantics, declaration
# flags, retry-policy answers, actions and retryability. This spec projects
# every declared (registered Step kind, canonical Problem, registered retry
# policy) into that domain and calls the production decisions.
RSpec.describe "Recovery effect safety model conformance" do
  cases = FormalConformance.cases("recovery_effect_safety").index_by do |row|
    row.slice(
      "semantics", "declaration_automatic", "declaration_in_place",
      "policy_allows_in_place", "policy_allows_recovery", "action", "retryable", "kind_allows_in_place",
      "preserved_merge_train"
    )
  end

  SyntheticStep = Data.define(:kind, :details, :loop_id, :workflow)
  SyntheticWorkflow = Data.define(:work_definition)
  SyntheticDefinition = Data.define(:retry_policy)
  SyntheticClassification = Data.define(:classification, :retryable)

  def model_semantics(entry)
    case entry.repair_semantics
    when :operator_review then "operator_review"
    when :deterministic_idempotent then "deterministic_idempotent"
    else "other"
    end
  end

  def recovery_action(declaration)
    action = if declaration.with == :retry_step && declaration.session == :resume
      "resume"
    else
      Recovery::Plan::ACTIONS.fetch(declaration.with, "operator_only")
    end

    action
  end

  def model_action(action)
    return action if action.in?(%w[operator_only rebuild_unit wait fresh_implementation resume])

    "failed_step"
  end

  def result_for(workflow, step, declaration, permitted, action)
    mode = if !permitted || action.in?(%w[operator_only wait])
      "operator_only"
    elsif action == "fresh_implementation"
      "implementation"
    else
      "failed_step"
    end
    Recovery::Plan::Result.new(
      kind: declaration.code, recommended_action: permitted ? action : "operator_only",
      mode:,
      headline: "conformance", explanation: "conformance", guidance: declaration.guidance,
      workflow:, step:, run: nil, problem_code: declaration.code, declaration:,
      shape: nil, declared: permitted
    )
  end

  it "matches every registered step kind, declared problem and retry policy" do
    policies = WorkDefinitions.registry.values.map { |definition| definition.new.retry_policy }
      .uniq(&:class)

    Step::Kind.entries.each do |entry|
      Problem::Kind.values.each do |problem_code|
        declaration = entry.handler_class.recovery_for(problem_code)
        next if declaration.equal?(Steps::Base::UNDECLARED)

        policies.product([ false, true ]).each do |policy, preserved_merge_train|
          step = SyntheticStep.new(kind: entry.kind, details: {}, loop_id: nil, workflow: nil)
          workflow = SyntheticWorkflow.new(work_definition: SyntheticDefinition.new(retry_policy: policy))
          plan = Recovery::Plan.allocate
          plan.instance_variable_set(:@workflow, workflow)
          plan.instance_variable_set(:@explicit_step, step)

          permitted = plan.send(:permitted?, declaration, step)
          action = recovery_action(declaration)
          result = result_for(workflow, step, declaration, permitted, action)
          classification = SyntheticClassification.new(
            classification: problem_code, retryable: Problem::Kind.fetch(problem_code).retryable
          )
          policy_in_place = policy.respond_to?(:allows_in_place_rerun?) && policy.allows_in_place_rerun?
          policy_recovery = policy.respond_to?(:allows_recovery?) && policy.allows_recovery?(declaration.with, step)
          input = {
            "semantics" => model_semantics(entry),
            "declaration_automatic" => declaration.automatic,
            "declaration_in_place" => declaration.in_place?,
            "policy_allows_in_place" => policy_in_place,
            "policy_allows_recovery" => policy_recovery,
            "action" => model_action(action),
            "retryable" => classification.retryable,
            "kind_allows_in_place" => !entry.kind.in?(Run::NON_IDEMPOTENT_IN_PLACE_RETRY_STEP_KINDS),
            "preserved_merge_train" => preserved_merge_train
          }
          expected = cases.fetch(input)

          planner_action = WorkEngine::RepairPlanner::Policies::RetryableRunFailure.action_for_plan(
            plan: result, delayed_provider_retry: action == "wait", retry_budget_available: true,
            retry_whole_workflow_safe: true, branch_rewritten: false,
            session_available: true, workspace_available: true
          )
          dispatch_action = AutoRetryJob.dispatch_action(
            plan: result,
            retry_kind: preserved_merge_train ? AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND : "failed_step",
            fresh_workflow_required: false
          )
          lifecycle_scheduled = Runs::LifecyclePropagation.in_place_retry_classification?(
            classification, step:
          ) && entry.deterministic_idempotent_repair? &&
            !entry.kind.in?(Run::NON_IDEMPOTENT_IN_PLACE_RETRY_STEP_KINDS)

          aggregate_failures "#{entry.kind} / #{problem_code} / #{policy.class.name}" do
            expect(permitted).to eq(expected.fetch("permitted"))
            expect(result.automatic?).to eq(expected.fetch("plan_automatic"))
            expect(planner_action.to_s).to eq(expected.fetch("planner_action"))
            expect(dispatch_action&.to_s || "none").to eq(expected.fetch("dispatch_action")),
              "dispatch diverged for #{entry.kind} / #{problem_code} / #{policy.class.name}: #{input.inspect}"
            expect(lifecycle_scheduled).to eq(expected.fetch("lifecycle_scheduled"))
          end
        end
      end
    end
  end

  it "executes the real lifecycle scheduler guard for every operator-reviewed problem" do
    Step::Kind.entries.select { |entry| entry.repair_semantics == :operator_review }.each do |entry|
      Problem::Kind.values.each do |problem_code|
        classification = SyntheticClassification.new(
          classification: problem_code, retryable: Problem::Kind.fetch(problem_code).retryable
        )
        step = SyntheticStep.new(kind: entry.kind, details: {}, loop_id: nil, workflow: nil)
        run = instance_double(Run, step:, job: nil)
        propagation = Runs::LifecyclePropagation.new(run)
        allow(RunFailureClassifier).to receive(:classify).with(run).and_return(classification)

        expect(propagation.send(:scheduled_in_place_step_retry?)).to be(false),
          "expected #{entry.kind} #{problem_code} lifecycle scheduling to stop"
      end
    end
  end
end
