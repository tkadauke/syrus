module Navigation
  class Dispatch
    MAX = 40
    MAX_SOURCES = 5
    BUDGET = 1.0
    PROVIDER_BUDGET = 0.4

    Context = Data.define(:user, :repository_ids, :repository_id, :page, :category, :limit, :deadline, :report_failure) do
      def cancelled? = Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    end

    def initialize(catalog, params, deadline = nil)
      @catalog = catalog
      @failed = false
      @deadline = deadline || now + BUDGET
      @params = params
      repository = Integer(params[:repositoryId].to_s, exception: false)
      @context = Context.new(user: catalog.user, repository_ids: catalog.repository_ids,
        repository_id: catalog.repository_ids.include?(repository) ? repository : nil,
        page: Target.safe_path?(params[:page]) ? params[:page] : nil,
        category: params.fetch(:category, "all"), deadline: @deadline, report_failure: -> { @failed = true },
        limit: (Integer(params[:limit].to_s, exception: false) || 20).clamp(1, MAX))
    end

    # Share the request budget and catalog, but isolate each provider's failure
    # flag and indexed discoveries. Fast sources leave more time for later ones.
    def search_many(providers, query)
      batches = {}
      providers.each_with_index do |source, index|
        start = now
        deadline = start + (@deadline - start) / (providers.size - index)
        batches[source] = self.class.new(@catalog, @params, deadline).search(source, query)
      end
      { batches: }
    end

    def search(provider, query)
      entry = @catalog.entries.find { |candidate| candidate.id == provider }
      return result([]) unless entry && query.is_a?(String) && query.length <= 256 && entry.eligible?(query, @context.category)

      # Only the originating adapter's indexed owners may reuse authorized
      # results, and only during this search. Saved IDs always resolve afresh.
      discovered = {}
      if entry.provider.respond_to?(:indexed_sources)
        collect = ->(source, id, result) { discovered[[ source, id ]] ||= result }
      end
      hits = invoke(entry, :search, query, &collect).select { |row| row.is_a?(Hash) }.index_by { |row| row[:id] }
      resolve_targets(hits.keys, hits, query:) do |adapter, source, id|
        discovered[[ source, id ]] if adapter.equal?(entry.provider)
      end
    end

    def resolve(ids) = resolve_targets(ids, {})

    private

    def resolve_targets(ids, hits, query: nil, &lookup)
      return result([]) unless ids.is_a?(Array)

      ids = ids.first(@context.limit).grep(String).uniq
      targets = {}
      batches = ids.group_by { |id| @catalog.owner(id) }.except(nil)
      batches.each_with_index do |(entry, batch), index|
        # Mixed-owner index hits share this request. Reserve a slice for every
        # remaining owner and redistribute unused time after fast responses.
        budget = (@deadline - now) / (batches.size - index)
        reuse = entry.descriptor[:indexed] ? lookup : nil
        invoke(entry, :resolve, batch.freeze, budget, &reuse).each do |row|
          next unless row.is_a?(Hash) && batch.include?(row[:id])
          targets[row[:id]] = Target.render(row, entry, @context, hits[row[:id]], query: query)
        end
      end
      result(ids.filter_map { |id| targets[id] })
    end

    def result(targets) = { targets:, failed: @failed }
    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def invoke(entry, operation, input, budget = PROVIDER_BUDGET, &block)
      deadline = [ @deadline, now + PROVIDER_BUDGET, now + budget ].min
      context = @context.with(deadline:)
      remaining = deadline - now
      if remaining <= 0
        @failed = true
        return []
      end
      provider = entry.provider
      response = Syrus::PluginInvocation.call(extension_point: :navigation_provider, provider:, operation:, timeout: remaining) do
        rows = provider.public_send(operation, input, context, &block)
        rows.is_a?(Array) ? rows.first(context.limit) : rows
      end
      @failed = true if response.is_a?(Syrus::PluginInvocation::Failed)
      response.is_a?(Array) ? response : []
    end
  end
end
