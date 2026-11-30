class Remediation
  # The one resolution rule (workflow-engine-v3 primitive B):
  #
  #   step override -> template override -> step declaration -> problem default
  #
  # Overrides preserve their explicit runtime/template meaning. Ordinary
  # classified failures come from the handler declaration, and the work
  # definition may only allow or veto that answer.
  class Resolver
    def self.call(...) = new(...).call

    # `problem`   -- the Problem being remediated, if one was classified
    # `step`      -- the Step that failed, when there is one
    # `workflow`  -- the Workflow the step belongs to
    def initialize(problem: nil, step: nil, workflow: nil, retry_policy: nil)
      @problem = problem
      @step = step
      @workflow = workflow
      @retry_policy = retry_policy
    end

    def call
      step_override || template_override || gate(step_declaration || legacy_unclassified_policy || problem_default)
    end

    private

    attr_reader :problem, :step, :workflow

    # Tier 1. A specific step instance was told what to do -- an operator
    # decision, or a runtime patch. Nothing writes this yet.
    def step_override
      action = step&.details.to_h["remediation"]
      return nil if action.blank?

      build(action, source: :step_override)
    end

    # Tier 2. The template said what this node does on failure. The producers
    # are Workflows::Try#on_failure branches and RetryUntil's repair step;
    # both still run their own code, so this reads only what a template has
    # explicitly recorded.
    def template_override
      action = template_node_remediation
      return nil if action.blank?

      build(action, source: :template_override)
    end

    # Tier 3. The handler declaration is the recovery answer. The work
    # definition may veto it, but must not substitute a different action.
    def step_declaration
      return nil unless step

      code = problem&.code || step.details.to_h["failure_code"]
      declaration = Step::Kind.recovery_handler_for(step.kind).recovery_for(code)
      return nil if declaration.equal?(Steps::Base::UNDECLARED)

      Remediation[declaration.with, source: :step_declaration]
    end

    # Tier 4. The problem's own default, from Problem::Kind.
    def problem_default
      return Remediation[:fail, source: :problem_default] unless problem

      Remediation[problem.default_remediation, source: :problem_default]
    end

    # Old persisted failures and a number of internal callers predate failure
    # codes. Keep those retryable through the definition until they acquire
    # evidence; classified failures always take the declaration path above.
    def legacy_unclassified_policy
      return nil if problem || step&.details.to_h["failure_code"].present?

      policy = work_definition_retry_policy
      return nil unless policy
      return Remediation[:rebuild_unit, source: :work_definition] if policy.respond_to?(:rebuild_unit?) && policy.rebuild_unit?(step)
      return Remediation[:resume_step, source: :work_definition] if policy.respond_to?(:continuation?) && policy.continuation?(step)
      return Remediation[:restart_workflow, source: :work_definition] if policy.respond_to?(:new_attempt?) && policy.new_attempt?(step)
    end

    def gate(remediation)
      policy = work_definition_retry_policy
      return remediation unless policy&.respond_to?(:allows_recovery?)
      return remediation if policy.allows_recovery?(remediation.action, step)

      Remediation[:fail, source: :work_definition]
    end

    # A Workflow's own trigger_kind can differ from the WorkUnit that actually
    # owns its retry policy -- a `merge_train` trigger_kind Workflow can be a
    # member attempt owned by a `job_bundle` WorkUnit, for example. Prefer the
    # WorkUnit's kind the same way WorkEngine::RepairPlanner already does, so
    # routing that reconciliation-plane decision through this resolver doesn't
    # change which retry policy answers.
    def work_definition_retry_policy
      return @retry_policy if @retry_policy
      return nil unless workflow

      WorkDefinitions.for(workflow.work_unit&.kind || workflow.trigger_kind).retry_policy
    rescue WorkDefinitions::UnknownKind
      nil
    end

    def template_node_remediation
      return nil unless workflow.respond_to?(:chain_template)

      nodes = workflow.chain_template
      return nil unless nodes.is_a?(Array) && step

      node = nodes.find { |candidate| candidate.is_a?(Hash) && candidate["kind"] == step.kind }
      node && node["remediation"]
    end

    def build(action, source:)
      Remediation[action.to_sym, source: source]
    rescue ArgumentError
      # An override naming something outside the closed set is a bug in
      # whatever wrote it, not a reason to abandon the failure being handled.
      Rails.logger.warn("[Remediation] ignoring unknown #{source} action=#{action.inspect}")
      nil
    end
  end
end
