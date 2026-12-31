module Incidents
  # The event is a wake-up only. The committed proposal owns the mapping
  # to the Job, even when delivery is delayed or repeated.
  class FollowUpFiling
    include Syrus::Host::DomainSubscriber

    def self.subscriptions = { "job.created" => :attach }

    def self.attach(event)
      return unless Incidents.enabled? && event[:job_id]

      proposals = Syrus::Host::ChatProposalRecord.where(kind: "job", state: "confirmed", job_id: event[:job_id])
      FollowUp.where(chat_proposal_id: proposals.select(:id), work_link_id: nil).find_each do |candidate|
        incident = candidate.incident
        incident.with_lock do
          next if incident.merged_into_id

          item = FollowUp.lock.find_by(id: candidate.id, incident: incident, work_link_id: nil)
          next unless item

          proposal = proposals.find_by(id: item.chat_proposal_id, repository_id: item.repository_id)
          next unless proposal&.filed_at

          next unless authorized?(item, proposal.job_id)

          link!(item, proposal.job_id, item.author)
        end
      end
    end

    # Both callers hold the incident lock and authorize the actor against the filed Job.
    def self.link!(item, job_id, actor)
      ref = job_id.to_s
      link = WorkLink.for_target("job", ref).find_or_create_by!(incident: item.incident, relationship: "prevents") do |row|
        row.target_type = "job"
        row.target_ref = ref
        row.target_key = Digest::SHA256.hexdigest(ref)
        row.author = actor
      end
      # A responder can assign the new Job before this event arrives.
      # Preserve that explicit assignment instead of showing it twice.
      if (assigned = FollowUp.find_by(work_link: link))
        item.destroy!
        assigned.update!(chat_proposal_id: item.chat_proposal_id)
      else
        item.update!(work_link: link)
      end
      item.incident.touch
      link
    end

    def self.authorized?(item, job_id)
      user = Syrus::Host::UserRecord.find_by(id: item.author.fetch("user_id"))
      return false unless user

      policy = DecisionPolicy.new(item.incident, {})
      policy.lock_access!(user, additional_ids: [ item.repository_id ])
      return false unless policy.visible?(user)
      return false unless Syrus::Host::RepositoryRecord.writable_by(user).exists?(id: item.repository_id)
      return false unless Syrus::Host::JobRecord.visible_to(user).exists?(id: job_id, repository_id: item.repository_id)

      if (coworker_id = item.author["coworker_id"])
        CoworkerResponder.exists?(incident: item.incident, user_id: user.id, coworker_id: coworker_id)
      else
        Responder.exists?(incident: item.incident, user_id: user.id)
      end
    end
  end
end
