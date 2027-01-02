require "syrus/host/visual_actions"

module SyrusBrowser
  class VisualActions
    KEY = "visual"
    COMMANDS = { "run_visual_review" => :review, "run_visual_diff" => :comparison }.freeze

    def self.discover(context)
      targets = Syrus::Host::VisualActions.targets(context)
      COMMANDS.transform_values { |capability| targets.any? { |item| item[capability] } }
    end

    def self.lookup(key, query, context)
      capability = COMMANDS.fetch(key)
      Syrus::Host::VisualActions.targets(context, query:).filter_map { |item| item[:choice] if item[capability] }
    end
  end
end
