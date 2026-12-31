require "rails_helper"
require "tmpdir"

RSpec.describe Python::Engine do
  describe "PluginRegistry registration" do
    subject(:registration) do
      Syrus::PluginRegistry.all_plugins.find { |r| r.name == "python" }
    end

    after do
      Syrus::PluginRegistry.reset!
    end

    it "registers itself with Syrus::PluginRegistry" do
      expect(registration).not_to be_nil
    end

    it "registers with the correct metadata" do
      expect(registration.version).to eq(Syrus::Host::PluginApi.default_version)
      expect(registration.prepare_priority).to eq(30)
      expect(registration.category).to eq("language")
    end

    it "registers its Ecosystem providers and none of the absorbed legacy points" do
      ecosystem = Syrus::Plugin::Family.fetch(:ecosystem)
      legacy = ecosystem.legacy_mappings.keys + ecosystem.unmapped_legacy_points
      expect(registration.provides.keys & legacy).to be_empty
      expect(registration.family_provides).to include(
        have_attributes(family: :ecosystem, provider: "Python::Ecosystem", capabilities: include(*%i[detect_prepare grader_diagnostics review_criteria prompt_context dependency_audit])),
        have_attributes(family: :ecosystem, provider: "Python::RuffEcosystem", capabilities: include(:autofix)),
        have_attributes(family: :ecosystem, provider: "Python::BlackEcosystem", capabilities: include(:autofix))
      )
    end
  end

  describe Python::PrepareDetector do
    around do |ex|
      Dir.mktmpdir("syrus-python-prepare-detector") { |dir| @dir = dir; ex.run }
    end

    def write(rel, contents = "")
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
    end

    it "does not detect a repo with no recognized signal" do
      expect(described_class.detect?(@dir)).to be false
      expect(described_class.prepare_commands(@dir)).to eq([])
    end

    it "uv.lock wins over poetry.lock, requirements.txt, and pyproject.toml" do
      write("pyproject.toml")
      write("requirements.txt")
      write("poetry.lock")
      write("uv.lock")

      expect(described_class.detect?(@dir)).to be true
      expect(described_class.prepare_commands(@dir)).to eq([ "uv sync" ])
    end

    it "poetry.lock wins over requirements.txt and pyproject.toml" do
      write("pyproject.toml")
      write("requirements.txt")
      write("poetry.lock")

      expect(described_class.prepare_commands(@dir)).to eq([ "poetry install" ])
    end

    it "requirements.txt wins over bare pyproject.toml" do
      write("pyproject.toml")
      write("requirements.txt")

      expect(described_class.prepare_commands(@dir)).to eq([ "pip install -r requirements.txt" ])
    end

    it "bare pyproject.toml → pip install -e ." do
      write("pyproject.toml")

      expect(described_class.prepare_commands(@dir)).to eq([ "pip install -e ." ])
    end

    it "declares .python-version as its mise version file" do
      expect(described_class.mise_version_file).to eq(".python-version")
    end

    describe ".span_labels" do
      it "labels pytest, ruff, and mypy command spans for worker-health diagnostics" do
        labels = described_class.span_labels

        expect(labels.find { |(pattern, _)| pattern.match?("pytest --json-report") }.last).to eq("pytest")
        expect(labels.find { |(pattern, _)| pattern.match?("ruff check .") }.last).to eq("ruff")
        expect(labels.find { |(pattern, _)| pattern.match?("mypy .") }.last).to eq("mypy")
      end

      it "does not match unrelated commands" do
        labels = described_class.span_labels

        expect(labels.any? { |(pattern, _)| pattern.match?("black .") }).to be false
      end
    end
  end

  describe Python::PromptContext do
    it "returns a venv/uv activation reminder" do
      text = described_class.call(repository: nil, job: nil)

      expect(text).to include("virtual")
      expect(text).to include("uv run")
      expect(text).to include("poetry run")
    end
  end

  describe Python::ReviewCriteriaProvider do
    around do |ex|
      Dir.mktmpdir("syrus-python-review-criteria-provider") { |dir| @dir = dir; ex.run }
    end

    def write(rel, contents = "")
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
    end

    it "returns [] for a repo with no recognized Python signal" do
      expect(described_class.criteria(@dir)).to eq([])
    end

    it "contributes the type-hint criterion when a Python project is detected" do
      write("pyproject.toml")

      expect(described_class.criteria(@dir)).to include("Flag missing type hints on new public functions")
    end
  end

  describe Python::RuffFormatAutofix do
    around do |ex|
      Dir.mktmpdir("syrus-python-ruff-format-autofix") { |dir| @dir = dir; ex.run }
    end

    def write(rel, contents = "")
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
    end

    it "returns nil for a repo with no ruff config" do
      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py" ])).to be_nil
    end

    it "contributes ruff format . when a standalone ruff.toml is present" do
      write("ruff.toml")

      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py", "README.md" ])).to eq("ruff format app.py")
    end

    it "contributes ruff format . when pyproject.toml has a [tool.ruff] table" do
      write("pyproject.toml", "[tool.ruff]\nline-length = 100\n")

      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py" ])).to eq("ruff format app.py")
    end

    it "returns nil when pyproject.toml exists but has no [tool.ruff] table" do
      write("pyproject.toml", "[tool.black]\n")

      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py" ])).to be_nil
    end
  end

  describe Python::BlackAutofix do
    around do |ex|
      Dir.mktmpdir("syrus-python-black-autofix") { |dir| @dir = dir; ex.run }
    end

    def write(rel, contents = "")
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
    end

    it "returns nil for a repo with no pyproject.toml" do
      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py" ])).to be_nil
    end

    it "returns nil when pyproject.toml has no [tool.black] table" do
      write("pyproject.toml", "[tool.ruff]\n")

      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py" ])).to be_nil
    end

    it "contributes black . when pyproject.toml has a [tool.black] table" do
      write("pyproject.toml", "[tool.black]\nline-length = 88\n")

      expect(described_class.autofix_command(workspace_path: @dir, changed_files: [ "app.py", "README.md" ])).to eq("black app.py")
    end
  end
end
