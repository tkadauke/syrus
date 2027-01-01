module Incidents
  class TimelineEntry < Syrus::Host::Record
    self.table_name = "incident_timeline_entries"
    belongs_to :incident
    belongs_to :graph_root, class_name: "Incidents::TimelineEntry", optional: true
    has_many :timeline_changes
    has_many :mentions
    has_one :upload
    has_many :graph_snapshots, -> { where(version: 1).select(:id, :timeline_entry_id) }
    after_commit { SearchIndex.refresh(incident_id) if destroyed? || saved_change_to_body? }

    def self.validate_evidence!(incident, evidence)
      if evidence.start_with?("graph:")
        match = /\Agraph:([1-9]\d{0,17}):v([1-9]\d{0,8})\z/.match(evidence)
        raise Decisions::Invalid unless incident && match && GraphSnapshot.joins(:timeline_entry)
          .merge(where(incident: incident, id: match[1]).where.not(body: nil)).exists?(version: match[2])
        return
      end
      return unless evidence.start_with?("timeline:")

      id = evidence[/\Atimeline:([1-9]\d{0,17})\z/, 1]
      raise Decisions::Invalid unless incident && id && where(incident: incident, id: id).where.not(body: nil).exists?
    end

    def sync_mentions!(readers)
      ids = body.to_s.scan(/(?<![\w@])@user-([1-9]\d{0,17})\b/).flatten.map(&:to_i).uniq & readers
      ids.delete(user_id)
      mentions.where.not(user_id: ids).delete_all
      new_ids = ids - mentions.pluck(:user_id)
      return if new_ids.empty?

      mentions.insert_all!(new_ids.map { |id| { user_id: id } })
      rows = mentions.where(user_id: new_ids).pluck(:id).map do |id|
        { incident_id: incident_id, actor_id: user_id, mention_id: id, topic: "mention" }
      end
      Notice.insert_all!(rows)
    end
  end
end
