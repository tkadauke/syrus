require "rails_helper"

# Conformance (formal/ORACLE.md): queued_main_health_block.json covers every
# combination of queued/pre-run eligibility, the shared main-health gate, and
# the three release triggers. Each case calls the real plugin placement method
# and observes its real admission enqueue. A healthy queued admission and the
# health-change recovery sweep run through WorkUnits::Launcher; abandonment
# runs through WorkUnit's terminal lifecycle.
RSpec.describe "Main-health queued-block release model conformance" do
  cases = FormalConformance.cases("queued_main_health_block")
  let_it_be(:user) { Factories.user }

  it "covers every modeled input" do
    expected = [ true, false ].repeated_permutation(3).to_a.product(%w[admission recovery abandonment])
      .map { |bools, trigger| bools + [ trigger ] }

    expect(cases.map { |entry| entry.values_at("queued", "has_run", "gate", "trigger") }).to match_array(expected)
  end

  cases.each do |example|
    queued, has_run, gate, trigger, expected_placed, expected_wake, expected_released =
      example.values_at("queued", "has_run", "gate", "trigger", "placed", "wake_scheduled", "released")

    it "matches placement and #{trigger} release for queued=#{queued}, has_run=#{has_run}, gate=#{gate}" do
      repository = Factories.repository(
        user: user,
        risk_profile: "production",
        main_branch_health_enabled: true,
        main_branch_repair_blocks_work: gate,
        landing_paused: true,
        ci_health: "broken",
        grader_health: "healthy"
      )
      job = Factories.job_record(repository: repository, user: user, state: "queued")
      workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
      if has_run
        Factories.run(
          job: job,
          user: user,
          step: workflow.first_step,
          trigger_kind: workflow.trigger_kind,
          agent_provider: workflow.agent_provider
        )
      end
      workflow.update_columns(state: queued ? "queued" : "running")

      service = MainHealthChangedService.new(repository)
      freeze_time do
        wake = have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)
        if expected_wake
          expect { service.on_health_change! }.to wake.at(StepDispatcher::START_BLOCKED_BACKOFF.from_now).once
        else
          expect { service.on_health_change! }.not_to wake
        end
      end
      expect(workflow.work_unit.reload.blocked?).to eq(expected_placed)

      if expected_placed
        release_result = nil
        case trigger
        when "admission"
          repository.update!(ci_health: "healthy", landing_paused: false)
          workflow.job.reload.association(:repository).reset
          travel_to(StepDispatcher::START_BLOCKED_BACKOFF.from_now + 1.second) do
            release_result = WorkUnits::Launcher.start!(workflow.reload)
          end
        when "recovery"
          repository.update!(ci_health: "healthy")
          workflow.job.reload.association(:repository).reset
          service.recovered!
        when "abandonment"
          workflow.work_unit.mark_terminal!(:cancelled)
        end
      end

      # Another independent gate may immediately replace this block. The
      # property is specifically that the main-health block no longer owns
      # the WorkUnit, not that every possible reason to wait disappeared.
      released = workflow.work_unit.reload.blocked_reason != "main_branch_health"
      expect(released).to eq(expected_released), -> {
        "launcher=#{release_result&.to_h.inspect} main_health=#{workflow.job.repository.reload.main_health} " \
          "landing_paused=#{workflow.job.repository.landing_paused?} unit=#{workflow.work_unit.attributes.slice('state', 'blocked_reason', 'blocked_until', 'blocked_details').inspect}"
      }
    end
  end
end
