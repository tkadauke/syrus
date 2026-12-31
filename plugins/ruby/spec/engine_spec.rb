require "rails_helper"
require "tmpdir"

RSpec.describe Ruby::Engine do
  describe "PluginRegistry registration" do
    subject(:registration) do
      Syrus::PluginRegistry.all_plugins.find { |r| r.name == "ruby" }
    end

    after do
      Syrus::PluginRegistry.reset!
    end

    it "registers itself with Syrus::PluginRegistry" do
      expect(registration).not_to be_nil
    end

    it "registers with the correct metadata" do
      expect(registration.version).to eq(Syrus::Host::PluginApi.default_version)
      expect(registration.prepare_priority).to eq(10)
      expect(registration.category).to eq("language")
    end

    it "registers its Ecosystem providers and none of the absorbed legacy points" do
      family = Syrus::Plugin::Ecosystem::DEFINITION
      absorbed = family.legacy_mappings.keys | family.unmapped_legacy_points
      expect(registration.provides.keys.map(&:to_sym) & absorbed).to be_empty

      providers = registration.family_provides.index_by(&:provider)
      expect(providers.fetch("Ruby::Ecosystem").capabilities).to include(
        :detect_prepare, :grade_candidates, :grader_diagnostics, :review_criteria, :autofix,
        :dependency_audit, :focused_tests, :analyze_coverage, :affected_tests, :stall_diagnostics
      )
      %w[Ruby::RspecEcosystem Ruby::MinitestEcosystem].each do |provider|
        expect(providers.fetch(provider).capabilities).to include(:grader_types)
      end
    end

    # The parser point is hosted by test_insights, not core: the plugin that
    # ingests results owns the interface for parsing them.
    it "registers RspecParser into the test_insights parser point" do
      expect(registration.provides["test_insights:parser"]).to eq(Ruby::RspecParser)
      expect(Syrus::PluginRegistry.providers_for("test_insights:parser")).to include(Ruby::RspecParser)
    end

    it "leaves RSpec augmentor behavior unaffected by RubocopGraderAugmentor being registered alongside it" do
      Dir.mktmpdir("syrus-ruby-augmentors") do |dir|
        workspace_path = Pathname.new(dir)
        rspec_dir = workspace_path.join(".syrus/rspec-json")
        FileUtils.mkdir_p(rspec_dir)
        rspec_dir.join("worker-0.json").write(JSON.generate(
          "examples" => [ { "status" => "failed", "full_description" => "still works" } ]
        ))

        lines = Ruby::Ecosystem.grader_diagnostics(
          Syrus::Plugin::Context::GraderContext.new(
            name: "rspec", command: "bin/rspec", workspace_path:
          )
        )

        expect(lines).to include("still works\n")
      end
    end
  end

  describe Ruby::Ecosystem do
    around do |ex|
      Dir.mktmpdir("syrus-ruby-prepare-detector") { |dir| @dir = dir; ex.run }
    end

    it "detects a Gemfile at the repo root" do
      FileUtils.touch(File.join(@dir, "Gemfile"))
      expect(described_class.detect_prepare(repo_context).sole.detected?).to be true
    end

    it "does not detect a repo without a Gemfile" do
      expect(described_class.detect_prepare(repo_context).sole.detected?).to be false
    end

    it "contributes bundle install" do
      FileUtils.touch(File.join(@dir, "Gemfile"))
      expect(described_class.detect_prepare(repo_context).sole.commands).to include("bundle install")
    end

    it "declares .ruby-version as its mise version file" do
      FileUtils.touch(File.join(@dir, "Gemfile"))
      expect(described_class.detect_prepare(repo_context).sole.version_file).to eq(".ruby-version")
    end

    def repo_context = Syrus::Plugin::Context::RepoContext.new(repo_path: @dir)
  end

  describe Ruby::Ecosystem do
    around do |ex|
      Dir.mktmpdir("syrus-ruby-review-criteria-provider") { |dir| @dir = dir; ex.run }
    end

    it "returns [] for a repo with no Gemfile" do
      expect(described_class.review_criteria(repo_context)).to eq([])
    end

    it "contributes the N+1 criterion when a Gemfile is present" do
      FileUtils.touch(File.join(@dir, "Gemfile"))

      expect(described_class.review_criteria(repo_context)).to include("Flag new N+1 query patterns in ActiveRecord code")
    end

    def repo_context = Syrus::Plugin::Context::RepoContext.new(repo_path: @dir)
  end

  describe Ruby::Ecosystem do
    around do |ex|
      Dir.mktmpdir("syrus-ruby-rubocop-autofix") { |dir| @dir = dir; ex.run }
    end

    it "returns nil for a repo with no .rubocop.yml" do
      expect(described_class.autofix(workspace_context([ "lib/example.rb" ]))).to be_nil
    end

    it "contributes the autocorrect command when .rubocop.yml is present" do
      FileUtils.touch(File.join(@dir, ".rubocop.yml"))

      expect(described_class.autofix(workspace_context([ "lib/example.rb", "README.md" ]))).to eq(
        "bundle exec rubocop -a -- lib/example.rb"
      )
    end

    def workspace_context(changed_files)
      Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: @dir, changed_files:)
    end
  end

  describe Ruby::Ecosystem do
    around do |ex|
      Dir.mktmpdir("syrus-ruby-review-criteria-provider") { |dir| @dir = dir; ex.run }
    end

    it "returns [] for a repo with no Gemfile" do
      expect(described_class.review_criteria(repo_context)).to eq([])
    end

    it "contributes the N+1 criterion when a Gemfile is present" do
      FileUtils.touch(File.join(@dir, "Gemfile"))

      expect(described_class.review_criteria(repo_context)).to include("Flag new N+1 query patterns in ActiveRecord code")
    end

    def repo_context = Syrus::Plugin::Context::RepoContext.new(repo_path: @dir)
  end
end
