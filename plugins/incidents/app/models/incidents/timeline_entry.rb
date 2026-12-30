module Incidents
  class TimelineEntry < Syrus::Host::Record
    self.table_name = "incident_timeline_entries"
    belongs_to :incident
    has_many :timeline_changes
    has_many :mentions
    has_one :upload

    def self.validate_evidence!(incident, evidence)
      return unless evidence.start_with?("timeline:")

      id = evidence[/\Atimeline:([1-9]\d{0,17})\z/, 1]
      raise Decisions::Invalid unless incident && id && where(incident: incident, id: id).where.not(body: nil).exists?
    end

    def sync_mentions!(readers)
      ids = body.to_s.scan(/(?<![\w@])@user-([1-9]\d{0,17})\b/).flatten.map(&:to_i).uniq & readers
      ids.delete(user_id)
      mentions.where.not(user_id: ids).delete_all
      new_ids = ids - mentions.pluck(:user_id)
      mentions.insert_all!(new_ids.map { |id| { user_id: id } }) if new_ids.any?
    end
  end
end
