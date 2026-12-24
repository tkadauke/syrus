module Monitors
  # A shared module as the modules page reads it: its current source and the
  # monitors whose definitions reference it.
  class ModuleView
    def self.call(shared_module)
      version = shared_module.current_version
      {
        id: shared_module.id,
        name: shared_module.name,
        description: shared_module.description,
        version_number: version&.number,
        source: version&.source,
        updated_at: version&.created_at&.iso8601
      }
    end
  end
end
