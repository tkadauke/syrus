module Achievements
  class ReportActions
    KEY = "report"
    TITLES = %w[en de la].to_h do |locale|
      path = File.expand_path("../../frontend/i18n/locales/#{locale}/achievements.json", __dir__)
      [ locale, JSON.parse(File.read(path)) ]
    end.freeze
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
      # Use the same localized catalog as the award cards and filter before
      # limiting the authorized unlocks.
      titles = TITLES.fetch(I18n.locale.to_s, TITLES.fetch("en"))
      needle = query.strip.downcase
      labels = Registry.default.for_scope(SCOPES.fetch(context.focus[:id])).filter_map do |definition|
        path = definition.presentation["title_key"].to_s.delete_prefix("achievements:").split(".")
        label = path.empty? ? definition.key : titles.dig(*path) || definition.key
        [ definition.key, label ] if label.downcase.include?(needle) || definition.key.include?(needle)
      end.to_h
      scope.where(definition_key: labels.keys).limit(context.limit).map do |unlock|
        { type: "achievement", id: unlock.id.to_s, revision: unlock.definition_version.to_s,
          label: labels.fetch(unlock.definition_key) }
      end
    end
  end
end
