module Monitors
  module Packs
    REGISTRY = { "syrus_staging" => "Monitors::Packs::SyrusStaging" }.freeze

    def self.names = REGISTRY.keys
    def self.fetch(name, **arguments) = REGISTRY.fetch(name.to_s).constantize.new(**arguments)
  end
end
