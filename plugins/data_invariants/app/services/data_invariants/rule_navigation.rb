module DataInvariants
  class RuleNavigation
    include Syrus::Host::Navigation

    def self.navigation
      { key: "rules", owns: %w[entity:data_invariants.rule], routes: [ "/data_invariants/rules/:id" ],
        minQueryLength: 1 }
    end

    def self.available?(user) = ViewPolicy.new(user).allowed?("rules")

    def self.access_version(user)
      return "admin" if user.admin?

      ViewGrant.where(user_id: user.id, resource: "rules").cache_key_with_version
    end

    def self.search(query, context)
      term = query.strip.downcase
      return [] if term.empty? || context.cancelled?

      rules = ViewPolicy.new(context.user).rules
      table = Rule.arel_table
      name = table[:name].lower
      escaped = Rule.sanitize_sql_like(term, "!")
      matching = name.matches("%#{escaped}%", "!")
      rank = Arel::Nodes::Case.new
      if (number = term[/\A#?([1-9]\d{0,18})\z/, 1]) && number.to_i < 2**63
        identifier = table[:id].eq(number.to_i)
        matching = matching.or(identifier)
        rank.when(identifier).then(0)
      end
      rank.when(name.eq(term)).then(1).when(name.matches("#{escaped}%", "!")).then(2).else(3)

      kinds = %w[exact exact prefix fuzzy]
      rules.where(matching).order(rank, :name, :id).limit(context.limit).pluck(:id, rank).map do |id, score|
        { id: Syrus::Host::Navigation.entity("data_invariants.rule", id), matchKind: kinds.fetch(score) }
      end
    end

    def self.resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:data_invariants\.rule:([1-9]\d{0,18})\z/, 1] }
      rules = ViewPolicy.new(context.user).rules.where(id: numbers).joins(:target)
      rules.pluck(:id, :name, Target.arel_table[:name]).map do |id, name, target|
        { id: Syrus::Host::Navigation.entity("data_invariants.rule", id), title: name, category: "all",
          url: "/data_invariants/rules/#{id}", slug: "##{id}", icon: "database",
          breadcrumbs: [ I18n.t("data_invariants.navigation.title"), I18n.t("data_invariants.navigation.rules"), target ] }
      end
    end
  end
end
