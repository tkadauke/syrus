module Permissions
  # The invocation fingerprint binds the submitted arguments. A name in those
  # arguments can now refer to a different record, so also bind the resolved
  # resource to the identity reviewed by the operator.
  module RequestResource
    class Changed < ArgumentError; end

    module_function

    def projections(requests)
      requests.group_by(&:subject).each_with_object({}) do |(actor, rows), result|
        next unless actor.respond_to?(:permission_arguments_for_batch)

        executable = rows.select { |row| row.payload["arguments"].is_a?(Hash) && row.payload["tool_name"].present? }
        calls = executable.map { |row| [ row.payload["tool_name"], row.payload["arguments"].symbolize_keys ] }
        result.merge!(executable.map(&:id).zip(actor.permission_arguments_for_batch(calls)).to_h)
      end
    end

    def current?(request, item, descriptor, projections: {})
      return true unless descriptor.resource_scope_resolver
      return true if request.action == PermissionRequest::ACTION

      arguments = projections.fetch(request.id) do
        raw = request.payload.fetch("arguments").symbolize_keys
        actor = request.subject
        actor.respond_to?(:permission_arguments_for) ? actor.permission_arguments_for(request.payload.fetch("tool_name"), raw) : raw
      end
      resolved = descriptor.resource_scope.normalize(descriptor.resource_scope_for(arguments), context: { user: request.user })
      resolved.success? && resolved.value == item.resource_scope &&
        resolved.value.values.none? { |value| value.to_s.start_with?("unresolved:") }
    rescue KeyError, ArgumentError
      false
    end
  end
end
