module ReviewWorkspacePlugin
  class Shortcuts
    KEY = "shortcuts"
    RESERVED_SHORTCUTS = %w[a f d j k].freeze

    # These keys belong to the review screen, with no global palette commands.
    def self.discover(_context)
      {}
    end
  end
end
