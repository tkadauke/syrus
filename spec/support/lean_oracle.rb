require "open3"

# DOC-44 Phase 2: the Lean oracle's kernel model (`kernel.reconcile` in
# formal/SyrusModel/Oracle/Kernel.lean, served by `syrus_oracle`) and the
# projection that
# compares its diagnosis with the Ruby reconciler's. Both are reduced to the
# targets the kernel models -- Workflows whose descendants need cleanup, units
# that must take their Workflow's outcome, units whose locks must go.
#
# Specs using it run only where the oracle has been built (`cd formal && lake
# build syrus_oracle`), so the regular suite does not need Lean.
module LeanOracle
  BINARY = Rails.root.join("formal/.lake/build/bin/syrus_oracle")

  module_function

  def available?
    BINARY.executable?
  end

  KERNEL_MODEL = "kernel.reconcile".freeze

  # The kernel's report for one canonical world.
  def call(world) = answer(KERNEL_MODEL, world)

  # One model's answer for one input, over the shared oracle command line
  # (formal/ORACLE.md).
  def answer(model, input)
    out, status = Open3.capture2(BINARY.to_s, "answer", model, stdin_data: JSON.generate(input))
    raise "oracle failed (#{status.exitstatus}): #{out}" unless status.success?

    JSON.parse(out).fetch("output")
  end

  # One model's answers for many inputs in one oracle process (`answers`):
  # a simulator spec collects every input it exports and asks once.
  def answers(model, inputs)
    return [] if inputs.empty?

    out, status = Open3.capture2(BINARY.to_s, "answers", model, stdin_data: JSON.generate(inputs))
    raise "oracle failed (#{status.exitstatus}): #{out}" unless status.success?

    JSON.parse(out).fetch("outputs")
  end

  # The work-engine simulation scenarios a simulator spec replays, by name.
  def simulation_scenarios
    Dir[Rails.root.join("spec/fixtures/work_engine_simulations/*.yml")].sort.to_h { |path| [ File.basename(path, ".yml"), path ] }
  end

  def empty_targets
    { cleanup_workflows: Set.new, outcome_units: Set.new, lock_units: Set.new }
  end

  # Kernel issues projected onto modelled targets, accounting for implicit lock release.
  def kernel_targets(world, report)
    step_workflow = world.fetch("steps").to_h { |step| [ step.fetch("id"), step.fetch("workflow") ] }
    run_workflow = world.fetch("runs").to_h { |run| [ run.fetch("id"), step_workflow[run.fetch("step")] ] }
    lock_unit = world.fetch("locks").to_h { |lock| [ lock.fetch("key"), lock.fetch("unit") ] }
    targets = empty_targets
    report.fetch("issues").each do |issue|
      kind, body = issue.first
      case kind
      when "activeRunUnderTerminalWorkflow", "activeRunOnTerminalStep"
        targets[:cleanup_workflows] << run_workflow[body.fetch("run")]
      when "activeStepUnderTerminalWorkflow" then targets[:cleanup_workflows] << step_workflow[body.fetch("step")]
      when "activeUnitBehindTerminalWorkflow" then targets[:outcome_units] << body.fetch("unit")
      when "lockOfInactiveUnit" then targets[:lock_units] << lock_unit[body.fetch("key")]
      end
    end

    # A unit taking its Workflow's outcome loses its
    # locks in the same repair (WorkUnit#mark_terminal! releases them), so Ruby
    # reports only the outcome; the kernel's lock issue is implied by it.
    targets[:lock_units] -= targets[:outcome_units]

    targets
  end

  # Ruby issues projected onto the same targets.
  def ruby_targets(result)
    targets = empty_targets
    result.issues.each do |issue|
      case issue.kind
      when "cleanup_blocked_by_active_descendants", "active_run_on_terminal_step"
        targets[:cleanup_workflows].merge(issue.affected_ids[:workflow_ids])
      when "active_work_unit_terminal_workflow_locks"
        targets[:outcome_units].merge(issue.affected_ids[:work_unit_ids])
      when "terminal_work_unit_active_locks"
        targets[:lock_units].merge(issue.affected_ids[:work_unit_ids])
      end
    end
    targets
  end
end
