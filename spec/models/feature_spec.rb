require "rails_helper"

RSpec.describe Feature, type: :model do
  it "validates required metadata" do
    feature = Feature.new

    expect(feature).not_to be_valid
    expect(feature.errors.where(:slug, :blank)).to be_present
    expect(feature.errors.where(:category, :blank)).to be_present
    expect(feature.errors.where(:name, :blank)).to be_present
  end

  it "requires unique slugs" do
    Feature.create!(slug: "v2_sidebar", category: "Navigation", name: "V2 Sidebar")

    duplicate = Feature.new(slug: "v2_sidebar", category: "Navigation", name: "Duplicate")

    expect(duplicate).not_to be_valid
    expect(duplicate.errors.where(:slug, :taken)).to be_present
  end

  describe "custom-environment enablement" do
    it "rechecks readiness for every enable attempt on the same record" do
      feature = Feature.create!(
        slug: "coworker_custom_environments", category: "Labs",
        name: "Coworker custom environments", enabled: false
      )
      readiness = { healthy: true, checks: [] }
      allow(Features::CoworkerCustomEnvironmentsReadiness).to receive(:call) { readiness }

      expect(feature.update(enabled: true)).to be(true)
      expect(feature.update(enabled: false)).to be(true)
      readiness = { healthy: false, checks: [ { key: "worker", healthy: false, message: "offline" } ] }
      expect(feature.update(enabled: true)).to be(false)
      expect(feature.errors.where(:enabled, :prerequisites_unhealthy)).to be_present
      expect(feature.reload).not_to be_enabled
    end

    it "selects behavior again when the slug changes" do
      feature = Feature.new(slug: "ordinary", category: "Labs", name: "Ordinary", enabled: false)

      expect(feature.behavior).to be_a(Feature::Behavior)

      feature.slug = "coworker_custom_environments"

      expect(feature.behavior).to be_a(Feature::Behavior::CoworkerCustomEnvironments)
    end
  end

  describe ".enabled?" do
    it "returns the live enabled value for string or symbol slugs" do
      Feature.create!(slug: "enabled_feature", category: "Example", name: "Enabled", enabled: true)
      Feature.create!(slug: "disabled_feature", category: "Example", name: "Disabled", enabled: false)

      expect(Feature.enabled?("enabled_feature")).to be true
      expect(Feature.enabled?(:enabled_feature)).to be true
      expect(Feature.enabled?("disabled_feature")).to be false
    end

    it "returns false for unknown slugs" do
      expect(Feature.enabled?("missing")).to be false
    end

    it "memoizes lookups in Current for the request duration" do
      # The per-request memo, on its own: with the process cache below it off,
      # only Current stands between the update and the next read.
      previous_ttl = Feature.process_cache_ttl
      Feature.process_cache_ttl = 0
      feature = Feature.create!(slug: "memoized_feature", category: "Example", name: "Memoized", enabled: true)
      Current.feature_enabled_cache = {}

      expect(Feature.enabled?("memoized_feature")).to be true
      feature.update_column(:enabled, false)
      expect(Feature.enabled?(:memoized_feature)).to be true
      Current.reset
      expect(Feature.enabled?(:memoized_feature)).to be false
    ensure
      Feature.process_cache_ttl = previous_ttl
      Feature.clear_enabled_cache!
    end

    it "reuses a short process cache across Current resets" do
      previous_ttl = Feature.process_cache_ttl
      Feature.process_cache_ttl = 60.seconds
      feature = Feature.create!(slug: "process_cached_feature", category: "Example", name: "Process cached", enabled: true)

      Current.reset
      expect(Feature.enabled?("process_cached_feature")).to be true
      feature.update_column(:enabled, false)

      Current.reset
      expect(Feature.enabled?("process_cached_feature")).to be true
      Feature.clear_enabled_cache!
      expect(Feature.enabled?("process_cached_feature")).to be false
    ensure
      Feature.process_cache_ttl = previous_ttl
      Feature.clear_enabled_cache!
    end

    it "can clear memoized values" do
      Feature.create!(slug: "cleared_feature", category: "Example", name: "Cleared", enabled: true)
      Current.feature_enabled_cache = { "cleared_feature" => false }

      Feature.clear_enabled_cache!("cleared_feature")

      expect(Feature.enabled?("cleared_feature")).to be true
    end

    it "treats enabled beta features as disabled until beta mode is enabled" do
      feature = Feature.create!(slug: "beta_feature", category: "Labs", name: "Beta feature", enabled: true)
      feature.update_column(:experimental, true)
      Feature.clear_enabled_cache!

      expect(Feature.enabled?("beta_feature")).to be false

      AppSetting.current.update!(beta_mode_enabled: true)

      expect(Feature.enabled?("beta_feature")).to be true
    end

    it "clears cached effective values when beta mode changes" do
      AppSetting.current.update!(beta_mode_enabled: true)
      Feature.create!(slug: "cached_beta_feature", category: "Labs", name: "Cached beta feature", enabled: true, experimental: true)

      expect(Feature.enabled?("cached_beta_feature")).to be true

      AppSetting.current.update!(beta_mode_enabled: false)

      expect(Feature.enabled?("cached_beta_feature")).to be false
    end
  end


  describe ".chat_speech_to_text_enabled?" do
    it "is false when the row is absent and follows the row when present" do
      Feature.where(slug: "chat_speech_to_text").delete_all
      expect(Feature.chat_speech_to_text_enabled?).to eq(false)

      feature = Feature.create!(slug: "chat_speech_to_text", category: "Labs", name: "Chat speech-to-text", enabled: true)
      expect(Feature.chat_speech_to_text_enabled?).to eq(true)

      feature.update!(enabled: false)
      expect(Feature.chat_speech_to_text_enabled?).to eq(false)
    end
  end

  describe ".epicless_job_bundling_enabled?" do
    it "is false when the row is absent and follows the row when present" do
      Feature.where(slug: "epicless_job_bundling").delete_all
      expect(Feature.epicless_job_bundling_enabled?).to eq(false)

      feature = Feature.create!(slug: "epicless_job_bundling", category: "Labs", name: "Epicless Job bundling", enabled: true)
      expect(Feature.epicless_job_bundling_enabled?).to eq(true)

      feature.update!(enabled: false)
      expect(Feature.epicless_job_bundling_enabled?).to eq(false)
    end
  end

  describe ".persistent_mcp_sidecar_enabled?" do
    it "is false when the row is absent and follows the row when present" do
      Feature.where(slug: "persistent_mcp_sidecar").delete_all
      expect(Feature.persistent_mcp_sidecar_enabled?).to eq(false)

      feature = Feature.create!(slug: "persistent_mcp_sidecar", category: "Labs", name: "Persistent MCP sidecar", enabled: true)
      expect(Feature.persistent_mcp_sidecar_enabled?).to eq(true)

      feature.update!(enabled: false)
      expect(Feature.persistent_mcp_sidecar_enabled?).to eq(false)
    end
  end

  describe ".distributed_workflow_dag_enabled?" do
    it "requires both the instance feature and the repository opt-in" do
      repository = Factories.repository(distributed_workflow_dag_enabled: true)

      Feature.where(slug: "distributed_workflow_dag").delete_all
      expect(Feature.distributed_workflow_dag_enabled?(repository)).to eq(false)

      feature = Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
      expect(Feature.distributed_workflow_dag_enabled?(repository)).to eq(true)

      repository.update!(distributed_workflow_dag_enabled: false)
      expect(Feature.distributed_workflow_dag_enabled?(repository)).to eq(false)

      feature.update!(enabled: false)
      repository.update!(distributed_workflow_dag_enabled: true)
      expect(Feature.distributed_workflow_dag_enabled?(repository)).to eq(false)
    end
  end

  describe ".coding_mode_enabled?" do
    it "returns the flag value" do
      Feature.create!(slug: "coding_mode", category: "Labs", name: "Coding Mode", enabled: true)
      expect(Feature.coding_mode_enabled?).to be true
    end
  end

  describe ".local_mode_enabled?" do
    it "returns the flag value" do
      Feature.create!(slug: "local_mode", category: "Labs", name: "Local Mode", enabled: true)
      expect(Feature.local_mode_enabled?).to be true
    end
  end

  describe ".unlanding_enabled?" do
    it "defaults off when unset" do
      expect(Feature.unlanding_enabled?).to be false
    end

    it "returns the flag value" do
      Feature.create!(slug: "unlanding", category: "Labs", name: "Unlanding", enabled: true)
      expect(Feature.unlanding_enabled?).to be true
    end

    it "declares the unlanding flag experimental and default-off in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "unlanding" }
      expect(declaration).to have_attributes(category: "Labs", experimental: true, default_enabled: false, type: :boolean)
    end
  end

  describe ".emergency_land_enabled?" do
    it "returns the flag value" do
      Feature.create!(slug: "emergency_land", category: "Labs", name: "Emergency land", enabled: true)
      expect(Feature.emergency_land_enabled?).to be true
    end

    it "defaults off when unset" do
      expect(Feature.emergency_land_enabled?).to be false
    end
  end

  describe ".landing_lanes_enabled?" do
    it "defaults off and follows the configured flag" do
      expect(Feature.landing_lanes_enabled?).to be false

      Feature.create!(slug: "landing_lanes", category: "Labs", name: "Landing lanes", enabled: true, experimental: false)
      expect(Feature.landing_lanes_enabled?).to be true
    end

    it "declares the landing lanes flag experimental and default-off" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "landing_lanes" }
      expect(declaration).to have_attributes(category: "Labs", experimental: true, default_enabled: false, type: :boolean)
    end
  end

  describe ".execution_request_assertions_enabled?" do
    it "returns the flag value" do
      Feature.create!(
        slug: "execution_request_assertions",
        category: "Operations",
        name: "Execution request assertions",
        enabled: true
      )

      expect(Feature.execution_request_assertions_enabled?).to be true
    end
  end

  describe "declarations" do
    it "does not declare a visual_review flag in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "visual_review" }
      expect(declaration).to be_nil
    end

    it "declares the coding_mode labs flag default-on in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "coding_mode" }
      expect(declaration).to have_attributes(category: "Labs", default_enabled: true, type: :boolean)
    end

    it "declares the local_mode labs flag default-off in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "local_mode" }
      expect(declaration).to have_attributes(category: "Labs", default_enabled: false, type: :boolean)
    end

    it "declares the persistent_mcp_sidecar labs flag default-on in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "persistent_mcp_sidecar" }
      expect(declaration).to have_attributes(category: "Labs", default_enabled: true, type: :boolean)
    end


    it "declares the chat_speech_to_text labs flag default-off in config/features.yml" do
      declaration = YAML.load_file(Rails.root.join("config/features.yml")).fetch("features")
                        .find { |f| f["slug"] == "chat_speech_to_text" }
      expect(declaration).to include("category" => "Labs", "default" => false)
    end

    it "declares the performance logging operations flag default-off in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "performance_logging" }
      expect(declaration).to have_attributes(category: "Operations", default_enabled: false, type: :boolean)
    end

    it "declares the distributed workflow DAG operations flag default-off in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "distributed_workflow_dag" }
      expect(declaration).to have_attributes(category: "Operations", default_enabled: false, type: :boolean)
    end

    it "declares the epicless_job_bundling labs flag default-on in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "epicless_job_bundling" }
      expect(declaration).to have_attributes(category: "Labs", default_enabled: true, type: :boolean)
    end

    it "declares early Epic dependency execution experimental and default-off" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "early_epic_dependency_execution" }

      expect(declaration).to have_attributes(category: "Labs", experimental: true, default_enabled: false, type: :boolean)
    end

    it "declares the emergency_land labs flag default-off in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "emergency_land" }
      expect(declaration).to have_attributes(category: "Labs", default_enabled: false, type: :boolean)
    end

    it "declares the execution request assertions operations flag default-off in config/features.yml" do
      declaration = FeatureRegistry.declarations.find { |feature| feature.slug == "execution_request_assertions" }
      expect(declaration).to have_attributes(category: "Operations", default_enabled: false, type: :boolean)
    end
  end
end
