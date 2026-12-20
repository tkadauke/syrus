module Achievements
  # Contributes the reveal host to the Job detail page. The panel is offered only
  # while this user has an unacknowledged reveal about the Job being opened, so
  # a Job with nothing to reveal costs the page nothing.
  class UiSlots
    include Syrus::Plugin::UiSlot

    def self.ui_slots(slot:, context:)
      return [] unless Achievements.enabled?

      return profile_panel(context) if slot == "profile.detail"
      return instance_panel if slot == "instance.detail"
      return [] unless slot == "job.detail"

      job = context[:job]
      user = context[:user]
      return [] if job.blank? || user.blank?
      return [] if Achievements::Reveals.new(user).pending_for_subject("job", job.id).empty?

      [
        {
          id: "achievements.job_reveal",
          component: "achievements/JobReveal",
          order: 900,
          cacheable: false,
          props: { job_id: job.id }
        }
      ]
    end

    def self.profile_panel(context)
      profile_user = context[:profile_user]
      return [] if profile_user.blank? || context[:user].blank?

      [ { id: "achievements.profile_honors", component: "achievements/ProfileHonors",
          order: 60, cacheable: false,
          props: { profile_user_id: profile_user.id, owner: profile_user.id == context[:user].id } } ]
    end

    def self.instance_panel
      [ { id: "achievements.instance_annals", component: "achievements/InstanceAnnals",
          order: 60, cacheable: false } ]
    end
  end
end
