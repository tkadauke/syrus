module Ios
  class AssociatedDomains
    COMPONENTS = [
      { "/" => "/jobs/*" },
      { "/" => "/chats/*" },
      { "/" => "/epics/*" },
      { "/" => "/workflows/*" },
      { "/" => "/repositories/*" },
      { "/" => "/permissions/inbox" },
      { "/" => "/notifications" }
    ].freeze

    def self.from_env(env = ENV)
      app_ids = env.fetch("SYRUS_IOS_ASSOCIATED_APP_IDS", "").split(",").map(&:strip).select do |value|
        value.match?(/\A[A-Z0-9]{10}\.[A-Za-z0-9.-]+\z/)
      end
      new(app_ids)
    end

    attr_reader :app_ids

    def initialize(app_ids)
      @app_ids = app_ids.uniq.freeze
    end

    def configured? = app_ids.any?

    def payload
      {
        applinks: {
          apps: [],
          details: app_ids.map { |app_id| { appID: app_id, components: COMPONENTS } }
        }
      }
    end
  end
end

