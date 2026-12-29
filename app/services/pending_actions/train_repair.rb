module PendingActions
  class TrainRepair < Base
    def repair_action? = true

    def repair_snapshot_targets
      repair = Repairs::Train.new(train)
      repair.refuse!(:not_applicable) unless repair.authorized?(user)
      repair.members.map(&:job)
    end

    def execute
      job = train.jobs.find(payload.fetch("job_id"))
      repair = Repairs::Train.new(train)
      unless repair.heads.stringify_keys == payload["heads"]
        repair.refuse!(:train_head_changed)
      end
      LandingRetrier.repair!(train:, user:, origin: "tool", eject: ejected_id, reason:)
      job.reload
    end

    def validate_payload(errors)
      %w[job_id train_id heads].each do |key|
        errors.add(:payload, "#{key} is required") if payload[key].blank?
      end
      errors.add(:reason, "is required") if reason.blank?
    end

    def presentation_label
      I18n.t("repairs.#{self.class.action_key}", train: payload["train_id"], job: presentation_job_slug)
    end

    def presentation_detail = reason

    private

    def train = @train ||= MergeTrain.find(payload.fetch("train_id"))
  end
end
