class SolidQueueRunJobQuery
  def self.matching(scope:, run_id:, limit: nil)
    new(scope: scope, run_id: run_id, limit: limit).matching
  end

  def self.matching_any(scope:, run_ids:, limit: nil)
    new(scope: scope, run_ids: run_ids, limit: limit).matching
  end

  def initialize(scope:, run_id: nil, run_ids: nil, limit: nil)
    @scope = scope
    @run_ids = Array(run_ids || run_id).filter_map do |value|
      id = value.to_i
      id if id.positive?
    end.uniq
    @limit = limit
  end

  def matching
    return scope.none if run_ids.empty?

    if mysql?
      scope.where(
        "(JSON_UNQUOTE(JSON_EXTRACT(arguments, '$.arguments[0]')) IN (?) OR " \
          "JSON_UNQUOTE(JSON_EXTRACT(arguments, '$.arguments[0]._aj_globalid')) IN (?))",
        run_ids.map(&:to_s),
        run_ids.map { |id| "gid://syrus/Run/#{id}" }
      )
    else
      candidates = limit ? scope.limit(limit) : scope
      candidates.select { |job| argument_matches_run?(first_argument(job.arguments)) }
    end
  end

  private

  attr_reader :scope, :run_ids, :limit

  def mysql?
    scope.connection.adapter_name.downcase.include?("mysql")
  end

  def first_argument(arguments)
    payload = arguments.is_a?(String) ? JSON.parse(arguments) : arguments
    values = payload.is_a?(Hash) ? (payload["arguments"] || payload[:arguments]) : payload
    values.first if values.is_a?(Array)
  rescue JSON::ParserError, TypeError
    nil
  end

  def argument_matches_run?(argument)
    return run_ids.include?(argument.to_i) if argument.is_a?(Integer) || argument.is_a?(String)
    return false unless argument.is_a?(Hash)

    global_id = argument["_aj_globalid"] || argument[:_aj_globalid]
    run_ids.any? { |id| global_id == "gid://syrus/Run/#{id}" }
  end
end
