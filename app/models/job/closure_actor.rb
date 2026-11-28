class Job
  module ClosureActor
    module_function

    def type_for(actor, requested_by: nil)
      return "coworker" if actor&.respond_to?(:kind) && actor.kind == "coworker"
      return "agent" if requested_by.to_s == "agent"

      "human"
    end
  end
end
