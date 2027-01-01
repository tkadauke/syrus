module Incidents
  class SearchFilter
    Filters = Syrus::Host::Filters
    include Filters::BaseFilter

    def self.build_tree_from_url_params(_params) = nil

    class Text < Filters::Chips::Base
      filter_name "search"
      bucket :string
      operators :contains
      free_text_search true
      def self.label = I18n.t("incidents.search")

      def apply
        unsupported_op! unless op == :contains && value.is_a?(String)

        scope.where(id: SearchIndex.search(value, user: user.viewer, scope: scope, limit: nil).pluck(:incident_id))
      end
    end

    class RepositoryId < Filters::Chips::Base
      filter_name "repository_id"
      def self.label = I18n.t("incidents.filters.repository_id")
      bucket :fk
      operators :is, :is_not, :is_one_of, :is_none_of

      def apply
        unsupported_op! unless self.class.operators.include?(op)

        allowed = user.policy.repositories.where(id: Array(value)).select(:id)
        matching = IncidentRepository.where(repository_id: allowed).select(:incident_id)
        %i[is is_one_of].include?(op) ? scope.where(id: matching) : scope.where.not(id: matching)
      end
    end

    class Level < Filters::Chips::Base
      filter_name "level"
      def self.label = I18n.t("incidents.level")
      bucket :enum
      values "L1", "L2", "L3", "L4"
      operators :is

      def apply
        unsupported_op! unless op == :is && self.class.values.include?(value)

        scope.where(level: value)
      end
    end

    class Projected < Filters::Chips::Base
      bucket :enum
      operators :is
      values "true", "false"
      def self.label = I18n.t("incidents.filters.#{filter_name}")

      def self.schema_values(_user)
        values.map { |key| { "value" => key, "label" => I18n.t("incidents.filters.#{key}") } }
      end

      def apply
        unsupported_op! unless self.class.operators.include?(op) && value.is_a?(String) && value.present? &&
          (self.class.values.empty? || self.class.values.include?(value))

        ids = []
        scope.find_in_batches(batch_size: 200) { |records| ids.concat(matching(records)) }
        scope.where(id: ids)
      end
    end

    class State < Projected
      filter_name "state"
      values "scheduled", "active", "mitigated", "resolved", "reviewed", "completed"

      def apply
        unsupported_op! unless op == :is && self.class.values.include?(value)

        scope.where(id: user.ids_in_state(scope, value))
      end
    end

    class Recurring < Projected
      filter_name "recurring"

      def matching(records)
        ids = records.map(&:id)
        recurring = user.recurring_ids(ids)
        ids.select { |id| recurring.include?(id).to_s == value }
      end
    end

    class OpenFollowUp < Projected
      filter_name "open_follow_up"

      def matching(records)
        ids = records.map(&:id)
        work = user.follow_ups(ids)
        ids.select { |id| work.fetch(id, []).any? { |item| item[:outstanding] }.to_s == value }
      end
    end

    class LinkedWork < Projected
      filter_name "work"
      bucket :string
      operators :contains
      def self.values = []

      def matching(records)
        self.class.matches(user, records.map(&:id), value).keys
      end

      def self.matches(facts, ids, value)
        needle = value.strip.downcase
        links = facts.links(ids, types)
        reviews = review_matches(ids, needle)
        ids.each_with_object({}) do |id, hits|
          review = reviews[id]
          target = links[id].map { |row| reference(row) }.find { |ref| ref.downcase.include?(needle) }
          next unless review || target

          hits[id] = { reason: filter_name, signed: review.present?,
            snippet: (review ? review.fetch("lesson") : target).truncate(180) }
        end
      end

      def self.types = WorkLink::RELATIONS.keys
      def self.review_matches(_ids, _needle) = {}
      def self.reference(row) = "#{row.target_type}-#{row.target_ref}"
    end

    class Path < LinkedWork
      filter_name "path"
      def self.types = [ filter_name ]
      def self.reference(row) = row.target_ref.partition(":").last

      def self.review_matches(ids, needle)
        SearchFacts.lessons(ids).transform_values do |reviews|
          reviews.find { |review| review[filter_name.pluralize].to_s.downcase.include?(needle) }
        end
      end
    end

    class Component < Path
      filter_name "component"
    end

    LINK_FILTERS = [ Path, Component, LinkedWork ].index_by(&:filter_name).freeze

    class ResponderKey < Filters::Chips::Base
      filter_name "responder"
      bucket :string
      operators :is
      def self.label = I18n.t("incidents.filters.responder")

      def apply
        key = value == "me" ? user.viewer.id : value
        match = /\A(?:(user|coworker)-)?([1-9]\d{0,17})\z/i.match(key.to_s)
        unsupported_op! unless match && op == :is

        roster = match[1]&.downcase == "coworker" ? CoworkerResponder.where(coworker_id: match[2]) : Responder.where(user_id: match[2])
        scope.where(id: self.class.live_ids(scope, roster, :incident_id))
      end

      # Historical assignments can outlive the responder's last grant.
      def self.live_ids(scope, roster, column)
        roster.where(incident_id: scope.select(:id)).find_in_batches(batch_size: 200).flat_map do |rows|
          memberships = IncidentRepository.where(incident_id: rows.map(&:incident_id)).pluck(:incident_id, :repository_id)
          grants = DecisionPolicy.reader_grants(memberships.map(&:last).uniq)
          repositories = memberships.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
          rows.filter_map do |row|
            row[column] if repositories.fetch(row.incident_id, []).intersect?(grants.fetch(row.user_id, []))
          end
        end.uniq
      end

      def self.options(scope)
        humans = live_ids(scope, Responder, :user_id)
        options = Syrus::Host::UserRecord.where(id: humans).map do |person|
          { value: "user-#{person.id}", label: person.display_name }
        end
        live_ids(scope, CoworkerResponder, :coworker_id).each do |id|
          coworker = Syrus::Host::MentionableResolver.find(kind: "coworker", id: id)
          name = coworker&.display_name || "##{id}"
          options << { value: "coworker-#{id}", label: I18n.t("incidents.filters.coworker", name: name) }
        end
        options.sort_by { |option| option[:label] }
      end
    end

    # Bound repeated text lookups and subqueries from nested negations.
    def initialize(tree, user: nil, facts: SearchFacts.new(user))
      super(tree, user: user)
      @facts = facts
      pending = [ to_h ]
      nodes = negations = 0
      until pending.empty?
        node = pending.pop
        nodes += 1
        if node.key?("not")
          negations += 1
          pending << node.fetch("not")
        else
          pending.concat(node["and"] || node["or"] || [])
        end
        raise ArgumentError if nodes > 32 || negations > 4
      end
      @effective = completed(@ast) || Filters::Ast::EMPTY
      @children = Array(Filters::Ast.serialize(@effective)["and"])
      @search_index = @children.index do |chip|
        chip["field"] == "search" && chip["op"] == "contains" && chip["value"].is_a?(String)
      end
    end

    # FilterBar sends the empty editor value immediately. Preserve it in
    # to_h, but omit it even inside alternatives and negated groups.
    def completed(node)
      case node
      when Filters::Ast::Chip
        node unless (LINK_FILTERS.key?(node.field) || %w[responder repository_id].include?(node.field)) && node.value.blank?
      when Filters::Ast::NotNode
        child = completed(node.child)
        node.with(child: child) if child
      else
        children = node.children.filter_map { |child| completed(child) }
        node.with(children: children) if children.any? || node.children.empty?
      end
    end
    private :completed

    def apply(scope, tree = @effective)
      Filters::Compiler.call(tree, scope: scope, user: @facts, subject: :incident)
    end

    def linked_results(records, area)
      chip = LINK_FILTERS.fetch(area.fetch("field"))
      matches = chip.matches(@facts, records.map(&:id), area.fetch("value"))
      records.filter_map do |record|
        match = matches[record.id] || next
        tab = match[:signed] ? "review" : "work"
        [ record, match.merge(path: "#{record.web_path}?#{tab}=1#timeline") ]
      end
    end

    # Only ranked searches include historical source incidents after a merge.
    def list_scope(scope)
      @search_index ? scope : scope.canonical
    end

    # Keep the first required text match for ranking and excerpts. The
    # compiler evaluates all remaining constraints, including OR and NOT.
    def page(scope, offset, size)
      unless @search_index
        records = apply(scope.canonical).order(id: :desc).offset(offset).limit(size)
        area = @children.find { |chip| LINK_FILTERS.key?(chip["field"]) }
        return records.map { |record| [ record, {} ] } unless area

        return linked_results(records, area)
      end

      children = @children.dup
      query = children.delete_at(@search_index).fetch("value")
      filtered = apply(scope, Filters::Ast.parse("and" => children))
      rows = SearchIndex.search(query, user: @user, scope: filtered, limit: offset + size)
      SearchIndex.read(rows.drop(offset), user: @user, scope: filtered)
    end
  end
end
