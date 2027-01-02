module AdminMysql
  class ActionProvider
    KEY = "queries"

    def self.discover(context)
      return {} unless context.user.admin? && AdminMysql.enabled? && AdminMysql.mysql?

      { "terminate" => true }
    end

    def self.lookup(key, query, context)
      return [] unless discover(context)[key] && !context.cancelled?

      Inspector.new.active_threads(query:, limit: context.limit)
    end
  end
end
