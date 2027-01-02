module Actions
  class Dispatch
    Context = Data.define(:user, :route, :current, :focus, :selection, :limit, :deadline) do
      def cancelled? = Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    end

    def initialize(user, params)
      @user = user
      @params = params
      @id = params[:provider]
      @provider = Catalog.owner(@id)
    end

    def discover
      read(:discover) { |context| commands(context) }
    end

    def lookup
      key = @params[:command]
      query = @params[:query]
      return unless query.is_a?(String) && query.length <= 256 && key.is_a?(String) && Catalog::PART.match?(key)

      read(:lookup) do |context|
        next [] unless commands(context).any? { |row| row[:key] == key && !row[:disabled] }

        @provider.lookup(key, query, context).first(context.limit).filter_map do |row|
          target = Catalog.identity(row)
          label = row[:label] if target
          target.merge(label:) if target && label.is_a?(String) && label.present? && label.length <= 256
        end
      end
    end

    private

    def commands(context)
      @provider.discover(context).first(Catalog::MAX).filter_map do |key, status|
        next unless key.is_a?(String) && Catalog::PART.match?(key)
        next unless status == true || (status.is_a?(String) && status.present? && status.length <= 256)

        { key:, disabled: status == true ? nil : status }
      end
    end

    def read(operation)
      return unless @provider && @user.id == @params[:account]

      selection = @params[:selection]
      route = @params[:route]
      return unless route.is_a?(String) && route.length <= 512 && selection.is_a?(Array) && selection.size <= Catalog::MAX

      targets = selection.map { |row| Catalog.identity(row) }
      current = Catalog.identity(@params[:current])
      focus = Catalog.identity(@params[:focus])
      return if targets.include?(nil) || targets.uniq { |t| t.values_at(:type, :id) }.size != targets.size
      return if (@params[:current] && !current) || (@params[:focus] && !focus)

      context = Context.new(user: @user, route:, current:, focus:, selection: targets, limit: Catalog::MAX,
        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.4)
      response = Syrus::PluginInvocation.call(extension_point: :action_provider, provider: @provider, operation:, timeout: 0.4) do
        yield context
      end
      return unless Catalog.owner(@id).equal?(@provider)

      { rows: Syrus::PluginInvocation.value(response) || [], failed: response.is_a?(Syrus::PluginInvocation::Failed) }
    end
  end
end
