class Feature
  class Behavior
    REGISTRY = {
      "coworker_custom_environments" => "Feature::Behavior::CoworkerCustomEnvironments"
    }.freeze

    def self.for(feature)
      REGISTRY.fetch(feature.slug, name).constantize.new(feature)
    end

    def initialize(feature)
      @feature = feature
    end

    def validate_enablement; end

    def payload = {}

    private

    attr_reader :feature
  end
end
