module TeamDirectory
  class ProfileNavigation
    include Syrus::Host::Navigation

    TYPE = "team_directory.profile"
    PUBLIC_FIELDS = [ "CONCAT(COALESCE(first_name, ''), ' ', COALESCE(last_name, ''))", "name", "github_handle" ].freeze

    def self.navigation
      { key: "profiles", owns: [ "entity:#{TYPE}" ], routes: [ "/profiles/:id" ], minQueryLength: 1 }
    end

    # Directory profiles are instance-wide for signed-in operators.
    def self.available?(user)
      user.present? && SidebarPages.visible?
    end

    def self.search(query, context)
      query = query.strip
      term = query.delete_prefix("@")
      return [] if term.blank? || context.cancelled? || !context.user

      fields = query.start_with?("@") ? [ "github_handle" ] : PUBLIC_FIELDS
      condition = fields.map { |field| "(#{field} NOT LIKE '%@%' AND LOWER(#{field}) LIKE LOWER(:term) ESCAPE '!')" }.join(" OR ")
      Syrus::Host::Users.where(condition, term: "%#{ActiveRecord::Base.sanitize_sql_like(term, "!")}%")
        .order(:id).limit(context.limit).pluck(:id).map { |id| { id: Syrus::Host::Navigation.entity(TYPE, id) } }
    end

    def self.resolve(ids, context)
      return [] if context.cancelled? || !context.user

      numbers = ids.first(context.limit).filter_map { |key| key[/\Aentity:team_directory\.profile:([1-9]\d{0,18})\z/, 1] }
      users = Syrus::Host::Users.where(id: numbers).select(:id, :first_name, :last_name, :name, :github_handle)
      users.filter_map do |person|
        # team_display_name can guess a name from the private email address.
        name = [ person.profile_name, person.name ].find { |value| value.present? && !value.include?("@") }
        handle = "@#{person.github_handle}" if person.github_handle.present? && !person.github_handle.include?("@")
        next unless name || handle

        { id: Syrus::Host::Navigation.entity(TYPE, person.id), title: name || handle, subtitle: name && handle,
          category: "all", url: "/profiles/#{person.id}", icon: "team",
          parentId: Syrus::Host::Navigation.page("team_directory.index"),
          breadcrumbs: [ I18n.t("team_directory.team") ] }.compact
      end
    end
  end
end
