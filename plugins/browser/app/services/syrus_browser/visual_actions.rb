require "syrus/host/visual_actions"

module SyrusBrowser
  class VisualActions
    KEY = "visual"
    COMMANDS = { "run_visual_review" => :review, "run_visual_diff" => :comparison }.freeze

    def self.discover(context)
      COMMANDS.transform_values do |capability|
        Syrus::Host::VisualActions.targets(context, capability:, discover: true).any?
      end
    end

    def self.lookup(key, query, context)
      capability = COMMANDS.fetch(key)
      Syrus::Host::VisualActions.targets(context, query:, capability:).pluck(:choice)
    end
  end
end
