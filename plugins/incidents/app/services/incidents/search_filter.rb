module Incidents
  class SearchFilter
    Filters = Syrus::Host::Filters
    include Filters::BaseFilter

    class Text < Filters::Chips::Base
      filter_name "search"
      bucket :string
      operators :contains
      free_text_search true
      def self.label = I18n.t("incidents.search")

      def apply
        unsupported_op! unless op == :contains && value.is_a?(String)

        scope.where(id: SearchIndex.search(value, user: user, scope: scope, limit: nil).pluck(:incident_id))
      end
    end

    class RepositoryId < Filters::Chips::Base
      filter_name "repository_id"
      bucket :fk
      operators :is, :is_not, :is_one_of, :is_none_of

      def apply
        unsupported_op! unless self.class.operators.include?(op)

        allowed = Policy.new(user).repositories.where(id: Array(value)).select(:id)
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

    # Bound repeated text lookups and subqueries from nested negations.
    def initialize(tree, user: nil)
      super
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
    end

    def apply(scope, tree = @ast)
      Filters::Compiler.call(tree, scope: scope, user: @user, subject: :incident)
    end

    # Keep the first required text match for ranking and excerpts. The
    # compiler evaluates all remaining constraints, including OR and NOT.
    def page(scope, offset, size)
      children = Array(to_h["and"]).dup
      index = children.index { |chip| chip["field"] == "search" && chip["op"] == "contains" && chip["value"].is_a?(String) }
      unless index
        records = apply(scope.canonical).order(id: :desc).offset(offset).limit(size)
        return records.map { |record| [ record, {} ] }
      end

      query = children.delete_at(index).fetch("value")
      filtered = apply(scope, Filters::Ast.parse("and" => children))
      rows = SearchIndex.search(query, user: @user, scope: filtered, limit: offset + size)
      SearchIndex.read(rows.drop(offset), user: @user, scope: filtered)
    end
  end
end
