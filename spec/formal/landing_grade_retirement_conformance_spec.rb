require "rails_helper"

RSpec.describe "LandingGradeRetirement model conformance" do
  cases = FormalConformance.cases("landing_grade_retirement")

  let(:job) { Factories.job_record }

  def add_step(workflow, kind, position, loop_id:, skippable: true)
    state = skippable ? "queued" : "succeeded"
    Step.create!(workflow: workflow, kind: kind, position: position, loop_id: loop_id, iteration: 2, state: state)
  end

  def build_chain(shape)
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train")
    loop_id = SecureRandom.uuid
    repair = add_step(workflow, "landing_fix", 0, loop_id: loop_id, skippable: false)
    kinds = case shape
    when "ordinary_land" then %w[grader_collect grader grader_collect merge_train_land]
    when "land_after_rebase" then %w[grader grader_collect merge_train_land_after_rebase]
    when "foreign_before_land" then %w[grader pr_open merge_train_land]
    when "no_land" then %w[grader grader_collect]
    end
    chain = [repair]
    kinds.each_with_index do |kind, index|
      in_loop = %w[grader grader_collect].include?(kind)
      chain << add_step(workflow, kind, index + 1, loop_id: in_loop ? loop_id : nil, skippable: in_loop)
    end
    chain.each_cons(2) { |current, following| current.update!(next_step: following) }
    run = repair.runs.create!(job: job, trigger_kind: "merge_train", iteration: 2)
    [Steps::LandingFix.new(run), workflow, repair]
  end

  it "covers every chain and fence combination" do
    expect(cases.size).to eq(4 * 2**3)
  end

  cases.each do |example|
    it "matches #{example.slice('chain_shape', 'base_moved', 'evidence_bound', 'run_active')}" do
      handler, workflow, repair = build_chain(example.fetch("chain_shape"))
      land = handler.send(:merge_train_land_step_after_loop)
      handler.send(:retire_grade_loop_before!, land) if example.fetch("base_moved") && land

      barriers = workflow.steps.where(loop_id: repair.loop_id, kind: "grader_collect")
      tail = land ? workflow.steps.where(position: (repair.position + 1)...land.position) : Step.none
      outcome = if example.fetch("base_moved")
        :base_moved_recovery
      elsif !example.fetch("evidence_bound")
        :evidence_blocked
      elsif !example.fetch("run_active")
        :inactive
      else
        :merged
      end

      expect(!land.nil?).to eq(example.fetch("land_found"))
      expect(barriers.all?(&:retry_until_barrier_superseded?)).to eq(example.fetch("no_unsuperseded_barrier"))
      expect(land.present? && tail.where.not(state: "skipped").none?).to eq(example.fetch("stale_tail_clear"))
      expect(outcome == :base_moved_recovery).to eq(example.fetch("base_moved_recovery"))
      expect(outcome == :merged).to eq(example.fetch("merged"))
    end
  end
end
