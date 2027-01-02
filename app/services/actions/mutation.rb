module Actions
  # The endpoint supplies a fixed provider, command, policy scope and workflow.
  # A successful write must consume the revision of every selected record.
  class Mutation
    Stale = Syrus::Host::Actions::Stale

    def initialize(provider, command, account)
      @provider, @command, @account = provider, command, account
    end

    def apply!(targets, type:, scope:, eligible:, revision:)
      raise Stale unless targets.is_a?(Array) && targets.size.between?(1, Catalog::MAX)

      expected = targets.map { |row| Catalog.identity(row) || raise(Stale) }
      ids = expected.pluck(:id)
      raise Stale unless ids.uniq == ids && expected.all? { |row| row[:type] == type }

      ActiveRecord::Base.transaction(requires_new: true) do
        raise Stale unless Current.user && !Current.delegated_repository_ids && @provider

        user = Current.user.reload
        raise Stale unless user.id == @account && Catalog.owner(@command.rpartition(".").first).equal?(@provider)

        records = scope.call(user).where(id: ids).reorder(:id).lock.to_a
        raise Stale unless records.size == ids.size

        ordered = records.index_by { |record| record.id.to_s }.fetch_values(*ids) { raise Stale }
        ordered.zip(expected).each do |record, target|
          raise Stale unless eligible.call(user, record) && revision.call(record) == target[:revision]
        end
        result = yield user, ordered.freeze
        ordered.zip(expected).each do |record, target|
          raise Stale unless record.destroyed? || revision.call(record.reload(lock: true)) != target[:revision]
        end
        result
      end
    end
  end
end
