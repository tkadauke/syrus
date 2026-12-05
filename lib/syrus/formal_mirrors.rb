require "digest"
require "pathname"
require "prism"
require "yaml"
require_relative "plugin_roots"

module Syrus
  # Drift detection for the Lean models (formal/INTEGRATION.md, layer 2). Each
  # model under formal/SyrusModel (and each plugin's under
  # plugins/<name>/formal) is a hand-written mirror of specific Ruby methods.
  # formal/mirrors.yml, and each plugin's own formal/mirrors.yml, record per
  # model those methods and a hash of each method's source. When a mirrored
  # method changes, the recorded hash
  # no longer matches and spec/architecture/formal_mirrors_spec.rb fails, so
  # the model is reviewed in the same change. After reviewing it,
  # `bin/formal-mirrors --update` records the new hashes.
  #
  # A method is named by its file, the innermost class or module that defines
  # it, and its name: "Steps::PrOpen#ensure_stack_base_fresh!" is written as
  # owner "PrOpen", method "ensure_stack_base_fresh!". Singleton methods
  # (`def self.x`) are written with a leading "self.".
  module FormalMirrors
    MANIFEST = "formal/mirrors.yml".freeze
    # A plugin's models leave with the plugin (formal/PLUGINS.md), so each
    # plugin keeps its own manifest here, relative to the plugin directory.
    # Plugins are discovered, never listed: a deleted plugin is not found.
    PLUGIN_MANIFEST = "formal/mirrors.yml".freeze

    # base: the directory source paths are relative to ("" for core).
    # models_dir: the directory model names are relative to.
    Manifest = Data.define(:path, :base, :models_dir) do
      # The Lake package directory: formal/ for core, <plugin>/formal for a
      # plugin (formal/ORACLE.md).
      def package_dir = base.empty? ? File.dirname(path) : models_dir
      # Where the package's oracle writes its committed fixtures.
      def fixtures_dir = "#{package_dir}/fixtures"
    end

    # How a model's conformance is checked (formal/ORACLE.md, Part 1). A model
    # entry without a `conformance:` block reads as `pending`, so a package
    # added before its models are classified stays valid.
    MODES = %w[fixture sampled simulator none pending].freeze
    # Why a `none` model has no conformance check.
    REASONS = %w[concurrency external_service side_effect counterexample_only].freeze

    # spec: relative to the package owner's root, like mirror paths.
    Conformance = Data.define(:mode, :oracle, :spec, :domain, :reason, :note, :declared) do
      def self.pending = new(mode: "pending", oracle: nil, spec: nil, domain: nil, reason: nil, note: nil, declared: false)
    end

    ModelEntry = Data.define(:model, :manifest, :conformance) do
      def model_path = "#{manifest.models_dir}/#{model}"
      def spec_path = conformance.spec && (manifest.base.empty? ? conformance.spec : "#{manifest.base}/#{conformance.spec}")
      def fixture_path = conformance.oracle && "#{manifest.fixtures_dir}/#{conformance.oracle}.json"
    end

    Mirror = Data.define(:model, :path, :owner, :method, :sha, :base, :models_dir) do
      def source_path = base.empty? ? path : "#{base}/#{path}"
      def model_path = "#{models_dir}/#{model}"
      def label = "#{owner}#{method.start_with?('self.') ? '.' : '#'}#{method.delete_prefix('self.')} (#{source_path})"
    end

    module_function

    def manifest_path(root) = Pathname.new(root).join(MANIFEST)

    def manifests(root)
      root = Pathname.new(root)
      core = root.join(MANIFEST).file? ? [ Manifest.new(path: MANIFEST, base: "", models_dir: "formal/SyrusModel") ] : []
      plugins = plugin_directories(root).filter_map do |directory|
        next unless directory.join(PLUGIN_MANIFEST).file?

        base = directory.relative_path_from(root).to_s
        Manifest.new(path: "#{base}/#{PLUGIN_MANIFEST}", base: base, models_dir: "#{base}/formal")
      end
      core + plugins
    end

    # Bundled plugins only, for now: whether third-party plugins' models are
    # checked too is open (formal/PLUGINS.md, NY54).
    def plugin_directories(root)
      roots = Syrus::PluginRoots.new(application_root: root, external_path: nil, synced_path: nil)
      roots.plugin_directories.select { |directory| roots.built_in?(directory) }
    end

    def mirrors(root)
      manifests(root).flat_map { |manifest| manifest_mirrors(root, manifest) }
    end

    def manifest_mirrors(root, manifest)
      data = YAML.safe_load_file(Pathname.new(root).join(manifest.path))
      Array(data.fetch("models")).flat_map do |entry|
        Array(entry.fetch("mirrors")).map { |mirror| build_mirror(entry, mirror, manifest) }
      end
    end

    # Every model entry of every manifest, with its conformance declaration.
    def models(root)
      manifests(root).flat_map do |manifest|
        Array(YAML.safe_load_file(Pathname.new(root).join(manifest.path)).fetch("models")).map do |entry|
          ModelEntry.new(model: entry.fetch("model"), manifest:, conformance: build_conformance(entry["conformance"]))
        end
      end
    end

    def build_conformance(raw)
      return Conformance.pending if raw.nil?

      Conformance.new(mode: raw["mode"].to_s, oracle: raw["oracle"], spec: raw["spec"], domain: raw["domain"],
        reason: raw["reason"], note: raw["note"], declared: true)
    end

    def build_mirror(entry, mirror, manifest)
      Mirror.new(model: entry.fetch("model"), path: mirror.fetch("path"), owner: mirror.fetch("owner"),
        method: mirror.fetch("method"), sha: mirror["sha"], base: manifest.base, models_dir: manifest.models_dir)
    end

    # The hash of the method's source, or nil when the method is not found.
    def current_sha(root, mirror)
      source = method_source(Pathname.new(root).join(mirror.source_path), mirror.owner, mirror.method)
      source && Digest::SHA256.hexdigest(source)[0, 16]
    end

    def method_source(file, owner, method)
      return nil unless file.file?

      singleton = method.start_with?("self.")
      name = method.delete_prefix("self.").to_sym
      found = find_def(Prism.parse(file.read).value, owner, name, singleton, nil)
      found&.slice
    end

    def find_def(node, owner, name, singleton, enclosing)
      return nil unless node.is_a?(Prism::Node)

      if node.is_a?(Prism::DefNode) && node.name == name && (node.receiver.is_a?(Prism::SelfNode)) == singleton && enclosing == owner
        return node
      end

      enclosing = constant_name(node.constant_path) if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
      node.compact_child_nodes.each do |child|
        found = find_def(child, owner, name, singleton, enclosing)
        return found if found
      end
      nil
    end

    # The last segment of `Foo::Bar` or `Bar`.
    def constant_name(path) = path.slice.split("::").last

    # Rewrites every manifest with current hashes, keeping each file's own
    # leading comment. Returns the mirrors whose hash changed.
    def update!(root)
      manifests(root).flat_map { |manifest| update_manifest!(root, manifest) }
    end

    def update_manifest!(root, manifest)
      path = Pathname.new(root).join(manifest.path)
      raw = path.read
      data = YAML.safe_load(raw)
      changed = []
      data.fetch("models").each do |entry|
        entry.fetch("mirrors").each do |mirror|
          record = build_mirror(entry, mirror, manifest)
          sha = current_sha(root, record) || raise(ArgumentError, "#{record.label} not found")
          changed << record unless sha == mirror["sha"]
          mirror["sha"] = sha
        end
      end
      leading = raw.lines.take_while { |line| line.start_with?("#") }.join
      path.write((leading.empty? ? header : leading) + data.to_yaml.delete_prefix("---\n"))
      changed
    end

    def header
      <<~YAML
        # Which Ruby methods each Lean model mirrors, with a hash of each method's
        # source (Syrus::FormalMirrors). spec/architecture/formal_mirrors_spec.rb
        # fails when a mirrored method changes: review the model, then run
        # `bin/formal-mirrors --update`.
      YAML
    end
  end
end
