module Achievements
  class ReportActions
    KEY = "report"
    SCOPES = { "honors" => "user", "annals" => "instance" }.freeze

    def self.discover(context)
      return {} unless context.focus&.fetch(:type) == "achievements_report" && SCOPES.key?(context.focus[:id])

      { "acknowledge" => true, "replay" => true, "reset" => true }
    end

    def self.lookup(key, query, context)
      return [] unless %w[acknowledge replay].include?(key) && discover(context).any?

      reveals = Reveals.new(context.user)
      scope = reveals.visible_unlocks.where(scope: SCOPES.fetch(context.focus[:id]))
      if key == "acknowledge"
        replayed = Replay.where(user_id: context.user.id).select(:unlock_id)
        scope = scope.live.or(scope.historical.where(id: replayed))
          .where.not(id: Acknowledgment.where(user_id: context.user.id).select(:unlock_id))
      end
      pattern = "%#{Unlock.sanitize_sql_like(query.downcase)}%"
      scope.where("LOWER(definition_key) LIKE ?", pattern).limit(context.limit).filter_map do |unlock|
        next unless reveals.definition_for(unlock)

        { type: "achievement", id: unlock.id.to_s, revision: unlock.definition_version.to_s,
          label: unlock.definition_key.split(".").last.tr("_", " ").capitalize }
      end
    end
  end
end
