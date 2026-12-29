module Mcp::Tools
  module TrainRepairSupport
    def propose_repair(job_id:, reason:, server_context:, action:, eject: nil)
      job = find_job!(job_id)
      train = Repairs::Train.latest(job)
      return Mcp::Tools.invalid(I18n.t("repairs.availability.train_superseded")) unless train

      chat_session = server_context.fetch(:chat_session)
      repair = Repairs::Train.new(train, eject:)
      unless accessible_jobs_scope.where(id: repair.heads.keys).count == repair.heads.size
        raise AuthorizationSupport::NotAccessible, "job not found or not accessible"
      end
      repair.verify!(chat_session.user)
      create_pending_admin_action(
        server_context:, chat_session:, action:, reason: reason.to_s.strip,
        payload: { "job_id" => job.id, "train_id" => train.id, "heads" => repair.heads.stringify_keys },
        message: I18n.t("repairs.#{action}", train: train.id, job: job.slug)
      )
    rescue PendingActions::PreconditionMoot => error
      Mcp::Tools.invalid(error.message)
    end
  end
end
