module PendingActions
  class RebuildMergeTrain < TrainRepair
    action_key "rebuild_merge_train"
    availability_operation :rebuild_train

    private

    def ejected_id = nil
  end
end
