module PendingActions
  class EjectTrainMember < TrainRepair
    action_key "eject_train_member"
    availability_operation :eject_member

    private

    def ejected_id = payload.fetch("job_id")
  end
end
