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
  ACTIVE_RUN_STATES = %w[queued running].freeze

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

  # The references in an exported world that point outside it: the
  # referential half of the kernel's `World.Valid`. A world exported from the
  # whole test database fails it when an earlier spec committed rows and its
  # cleanup removed only some of them, so the failure names the rows.
  def dangling_references(world)
    ids = ->(key) { world.fetch(key).to_set { |record| record.fetch("id") } }
    intents, units, workflows, steps = ids.call("intents"), ids.call("units"), ids.call("workflows"), ids.call("steps")
    world.fetch("units").flat_map do |unit|
      [ ("unit #{unit['id']} -> intent #{unit['intent']}" unless intents.include?(unit["intent"])),
        ("unit #{unit['id']} -> workflow #{unit['workflow']}" if unit["workflow"] && !workflows.include?(unit["workflow"])) ]
    end.compact +
      world.fetch("steps").filter_map { |step| "step #{step['id']} -> workflow #{step['workflow']}" unless workflows.include?(step["workflow"]) } +
      world.fetch("runs").filter_map { |run| "run #{run['id']} -> step #{run['step']}" unless steps.include?(run["step"]) } +
      world.fetch("locks").filter_map { |lock| "lock #{lock['key']} -> unit #{lock['unit']}" unless units.include?(lock["unit"]) }
  end

  def invalid_world_message(label, world)
    dangling = dangling_references(world)
    return "#{label}: world is not valid for the kernel: #{world}" if dangling.empty?

    "#{label}: world is not valid for the kernel; it references records outside it " \
      "(#{dangling.first(10).join(', ')}). Rows like these are usually left in the test database " \
      "by an earlier non-transactional spec, not exported by CanonicalWorld."
  end

  def empty_targets
    { cleanup_workflows: Set.new, outcome_units: Set.new, lock_units: Set.new }
  end

  # Kernel issues projected onto modelled targets, with the two documented
  # ordering exceptions applied.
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

    # Ordering exception 1: a unit taking its Workflow's outcome loses its
    # locks in the same repair (WorkUnit#mark_terminal! releases them), so Ruby
    # reports only the outcome; the kernel's lock issue is implied by it.
    targets[:lock_units] -= targets[:outcome_units]

    # Ordering exception 2: the kernel gives a unit its Workflow's outcome in
    # the same pass that cleans up that Workflow's Runs. Ruby waits for the
    # Runs first (`next if workflow.runs.active.exists?`) and reports the
    # outcome on a later pass, so while the Workflow still has active Runs the
    # kernel's outcome issue is not yet a Ruby issue.
    busy_workflows = world.fetch("runs").select { |run| ACTIVE_RUN_STATES.include?(run.fetch("state")) }
                          .to_set { |run| run_workflow[run.fetch("id")] }
    targets[:outcome_units] -= world.fetch("units").select { |unit| busy_workflows.include?(unit["workflow"]) }
                                    .map { |unit| unit.fetch("id") }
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
