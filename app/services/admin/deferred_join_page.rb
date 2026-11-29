module Admin
  # Loads one OFFSET page of a filtered, sorted relation as a deferred join.
  #
  # A plain `relation.offset(n).limit(m)` on an event table makes MySQL sort
  # whole rows -- including wide `details`/`metadata` JSON and `message`
  # TEXT -- for every row before the offset is discarded. Deep pages then
  # exhaust the sort buffer (`Out of sort memory`, error 1038). Sorting only
  # the primary key (plus the ORDER BY columns) keeps the sort narrow and lets
  # the sort-column indexes serve it; the full rows are then fetched by id
  # with an unordered primary-key lookup and put back in page order.
  module DeferredJoinPage
    module_function

    def load(relation, offset:, limit:)
      model = relation.klass
      ids = relation
        .except(:includes, :preload, :eager_load)
        .offset(offset)
        .limit(limit)
        .pluck(model.arel_table[model.primary_key])
      return [] if ids.empty?

      associations = relation.includes_values + relation.preload_values
      rows = model.where(model.primary_key => ids)
      rows = rows.preload(*associations) if associations.any?
      by_id = rows.index_by(&:id)
      ids.filter_map { |id| by_id[id] }
    end
  end
end
