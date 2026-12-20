module Coworkers
  class TurnAvailabilityGate
    REASON = "coworker_turn_in_flight"
    RETRY_DELAY = 1.minute

    def self.call(work_unit, step: nil, **)
      return Syrus::Host::WorkGateResult.pass unless step&.kind == "coworker_run"

      job = work_unit.workflow&.job || work_unit.member_jobs.first
      return Syrus::Host::WorkGateResult.pass unless job
      coworker = Coworkers::Coworker.find_by(id: job.origin_id) if job.origin == "coworkers"
      return Syrus::Host::WorkGateResult.block(
        reason: "coworker_inactive", details: { "coworker_id" => coworker.id, "state" => coworker.state }
      ) if coworker && coworker.state != "active"

      chat = Coworkers::BackgroundRunDestination.for_workflow!(work_unit.workflow)
      return Syrus::Host::WorkGateResult.pass unless chat&.turn_in_flight?

      Syrus::Host::WorkGateResult.block(
        reason: REASON,
        retry_at: RETRY_DELAY.from_now,
        details: { "coworker_id" => coworker.id, "chat_session_id" => chat.id }
      )
    rescue Coworkers::BackgroundRunDestination::Invalid => error
      Syrus::Host::WorkGateResult.block(reason: "coworker_destination_invalid", details: { "message" => error.message })
    end
  end
end
