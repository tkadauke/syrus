module Monitors
  # Compare all supplied IDs before Active Record can coerce a malformed value
  # or Rails can give the path precedence over the query or JSON body.
  class FailureLookup
    def self.call(*sources, path_id: nil, scope: Failure.all)
      ids = sources.flat_map { |source| source.slice("failure_id", "incident_id").values }
      ids << path_id unless path_id.nil?
      if ids.map(&:to_s).uniq.size > 1
        return Result.refused(Refusal.new(:failure_id_conflict, path: [ "failure_id" ]))
      end

      id = ids.first.to_s
      failure = scope.find_by(id: id) if id.match?(/\A[1-9]\d*\z/)
      return Result.ok(failure) if failure

      key = sources.any? { |source| source.key?("failure_id") } ? "failure_id" : "incident_id"
      Result.refused(Refusal.new(:incident_unknown, path: path_id ? [] : [ key ]))
    end
  end
end
