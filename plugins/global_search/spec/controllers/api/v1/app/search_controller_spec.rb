require "rails_helper"

RSpec.describe Api::V1::App::SearchController do
  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }

  before { Current.api_user = user }

  describe ".source_for" do
    it "wraps each built-in type in the common source interface" do
      controller_instance = described_class.new

      described_class::BUILT_IN_TYPES.each do |type|
        source = described_class.source_for(type, controller: controller_instance)

        expect(source).to respond_to(:search_rows)
        expect(source).to respond_to(:row_id_key)
        expect(source).to respond_to(:filtered_scope)
        expect(source).to respond_to(:result_json)
      end
    end
  end

  describe ".types" do
    it "includes the built-in types" do
      # Core's own types only; plugin-contributed ones are the next example's
      # subject, and naming one here makes its plugin undeletable.
      expect(described_class.types).to include("job", "epic", "chat")
    end

    it "appends a plugin-contributed type after the built-ins" do
      provider = Class.new do
        def self.search_type = "widget"
        def self.filter_subject = :job
        def self.row_id_key = :widget_id
        def self.search_rows(query:, user:, limit:) = []
        def self.result_json(row:, user:) = { id: 1 }
      end
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "search_plugin", version: "1.0.0", provides: { "global_search:source" => provider })

      types = described_class.types
      expect(types.index("widget")).to be > described_class::BUILT_IN_TYPES.map { |type| types.index(type) }.max
      expect(described_class.filter_subjects["widget"]).to eq(:job)
      expect(described_class.type_options).to include(include(type: "widget", label: "Widgets"))
    end

    it "drops a plugin type when the plugin is disabled" do
      provider = Class.new do
        def self.search_type = "widget"
        def self.filter_subject = :job
        def self.row_id_key = :widget_id
        def self.search_rows(query:, user:, limit:) = []
        def self.result_json(row:, user:) = { id: 1 }
      end
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "search_plugin", version: "1.0.0", provides: { "global_search:source" => provider })
      PluginRecord.find_or_create_by!(name: "search_plugin").update!(enabled: false, disableable: true)

      expect(described_class.types).not_to include("widget")
    end

    it "drops plugin types when the global_search host is disabled" do
      provider = Class.new do
        def self.search_type = "widget"
        def self.filter_subject = :job
        def self.row_id_key = :widget_id
        def self.search_rows(query:, user:, limit:) = []
        def self.result_json(row:, user:) = { id: 1 }
      end
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "search_plugin", version: "1.0.0", provides: { "global_search:source" => provider })
      PluginRecord.find_or_create_by!(name: "global_search").update!(enabled: false, disableable: true)

      expect(described_class.types).not_to include("widget")
    end
  end
end
