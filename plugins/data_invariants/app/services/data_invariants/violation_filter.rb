module DataInvariants
  # Keep rule and check drill-downs in bookmarkable URLs alongside the filter.
  class ViolationFilter
    Filters = Syrus::Host::Filters
    MAX_NODES = 32
    MAX_NEGATIONS = 4

    class Search < Filters::Chips::Base
      filter_name "search"
      bucket :string
      operators :contains
      free_text_search true

      def apply
        unsupported_op! unless op == :contains && String === value
        pattern = "%#{escape_like(value)}%"
        policy = ViewPolicy.new(user)
        names = policy.rules.where("name LIKE ? ESCAPE #{like_escape_sql}", pattern)
        matches = scope.where("disposition_reason LIKE ? ESCAPE #{like_escape_sql}", pattern).or(scope.where(rule_id: names))
        return matches unless /\A#?[1-9]\d{0,17}\z/.match?(value)

        number = value.delete_prefix("#").to_i
        matches.or(scope.where(rule_id: number)).or(scope.where(fingerprint: policy.violations.where(id: number).select(:fingerprint)))
      end
    end

    class Status < Filters::Chips::Base
      filter_name "status"
      bucket :enum
      operators :is
      values "open", "resolved", *Violation::DECISIONS

      def apply
        unsupported_op! unless op == :is && self.class.values.include?(value)

        predicates = { "open" => { open_slot: 1 }, "resolved" => { open_slot: nil } }
        scope.where(predicates.fetch(value) { { disposition: value } })
      end
    end

    attr_reader :tree

    def initialize(encoded, user)
      @user = user
      @ast = Filters::Ast.parse(Filters::QueryParam.decode(encoded))
      @tree = Filters::Ast.serialize(@ast)
      validate_complexity!
    rescue ArgumentError
      raise ActiveRecord::RecordNotFound
    end

    def apply(scope)
      Filters::Compiler.call(@ast, scope: scope, user: @user, subject: :invariant_violation)
    rescue ArgumentError, KeyError
      raise ActiveRecord::RecordNotFound
    end

    private

    # Each NOT can duplicate the accumulated scope in a subquery. Count
    # negations across the whole tree, including siblings in a flat AND.
    def validate_complexity!
      pending = [ tree ]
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
        raise ActiveRecord::RecordNotFound if nodes > MAX_NODES || negations > MAX_NEGATIONS
      end
    end
  end
end
