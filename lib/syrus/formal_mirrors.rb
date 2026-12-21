require "digest"
require "pathname"
require "prism"
require "yaml"
require_relative "plugin_roots"

module Syrus
  # Drift detection for the Lean models (formal/INTEGRATION.md, layer 2). Each
  # model under formal/SyrusModel (and each plugin's under
  # plugins/<name>/formal) is a hand-written mirror of specific Ruby methods.
  # formal/mirrors/*.yml, and each plugin's own equivalent directory, record per
  # model those methods and a hash of each method's source. When a mirrored
  # method changes, the recorded hash
  # no longer matches and spec/architecture/formal_mirrors_spec.rb fails, so
  # the model is reviewed in the same change. After reviewing it,
  # `bin/formal-mirrors --update` records the new hashes.
  #
  # A method is named by its file, the innermost class or module that defines
  # it, and its name: "Steps::PrOpen#ensure_stack_base_fresh!" is written as
  # owner "PrOpen", method "ensure_stack_base_fresh!". Singleton methods
  # (`def self.x`) are written with a leading "self.". A model that reads a
  # constant (a lookup table, a list of kinds) mirrors it with `constant:` in
  # place of `method:`: "Step::Kind::REMEDIATIONS" is owner "Kind", constant
  # "REMEDIATIONS". A class built by `Name = Data.define do ... end` (or
  # Struct.new, Class.new) is owner "Name".
  #
  # Some models describe code outside Ruby: the Go CLI or the TypeScript of the
  # desktop app and the web frontend. Those mirror a top-level function with
  # `function:` (no owner), see function_source; a TypeScript class method is
  # `function: Class.method`.
  module FormalMirrors
    MANIFEST = "formal/mirrors.yml".freeze
    MANIFEST_DIRECTORY = "formal/mirrors".freeze
    # A plugin's models leave with the plugin (formal/PLUGINS.md), so each
    # plugin keeps its own manifest here, relative to the plugin directory.
    # Plugins are discovered, never listed: a deleted plugin is not found.
    PLUGIN_MANIFEST = "formal/mirrors.yml".freeze
    PLUGIN_MANIFEST_DIRECTORY = "formal/mirrors".freeze

    # base: the directory source paths are relative to ("" for core).
    # models_dir: the directory model names are relative to.
    Manifest = Data.define(:path, :base, :models_dir) do
      # The Lake package directory: formal/ for core, <plugin>/formal for a
      # plugin (formal/ORACLE.md).
      def package_dir = base.empty? ? File.dirname(models_dir) : models_dir
      # Where the package's oracle writes its committed fixtures.
      def fixtures_dir = "#{package_dir}/fixtures"
    end

    # How a model's conformance is checked (formal/ORACLE.md, Part 1). A model
    # entry without a `conformance:` block reads as `pending`, so a package
    # added before its models are classified stays valid.
    MODES = %w[fixture sampled simulator interleaving none pending].freeze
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

    Mirror = Data.define(:model, :path, :owner, :method, :constant, :function, :sha, :base, :models_dir, :manifest_path, :scope) do
      def initialize(model:, path:, sha:, base:, models_dir:, manifest_path:, scope: nil, owner: nil, method: nil, constant: nil, function: nil)
        super
      end

      def source_path = base.empty? || scope == "core" ? path : "#{base}/#{path}"
      def model_path = "#{models_dir}/#{model}"
      def finding_label = "#{model} (#{manifest_path})"

      def label
        return "#{function}() (#{source_path})" if function

        name = constant ? "::#{constant}" : "#{method.start_with?('self.') ? '.' : '#'}#{method.delete_prefix('self.')}"
        "#{owner}#{name} (#{source_path})"
      end
    end

    module_function

    def manifest_path(root) = Pathname.new(root).join(MANIFEST)

    def manifests(root)
      root = Pathname.new(root)
      core_paths = manifest_paths(root, MANIFEST, MANIFEST_DIRECTORY)
      core = core_paths.map { |path| Manifest.new(path:, base: "", models_dir: "formal/SyrusModel") }
      plugins = plugin_directories(root).flat_map do |directory|
        base = directory.relative_path_from(root).to_s
        manifest_paths(directory, PLUGIN_MANIFEST, PLUGIN_MANIFEST_DIRECTORY).map do |path|
          Manifest.new(path: "#{base}/#{path}", base: base, models_dir: "#{base}/formal")
        end
      end
      core + plugins
    end

    # Per-model manifests are the current layout. A package-level manifest is
    # still accepted so third-party plugins can migrate independently.
    def manifest_paths(root, legacy, directory)
      root = Pathname.new(root)
      paths = Dir.glob("#{directory}/*.yml", base: root).sort
      paths.empty? && root.join(legacy).file? ? [ legacy ] : paths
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
      Array(data["models"]).flat_map do |entry|
        Array(entry.fetch("mirrors")).map { |mirror| build_mirror(entry, mirror, manifest) }
      end
    end

    # Every model entry of every manifest, with its conformance declaration.
    def models(root)
      manifests(root).flat_map do |manifest|
        Array(YAML.safe_load_file(Pathname.new(root).join(manifest.path))["models"]).map do |entry|
          ModelEntry.new(model: entry.fetch("model"), manifest:, conformance: build_conformance(entry["conformance"]))
        end
      end
    end

    # Oracle plumbing every package has by convention (formal/ORACLE.md): the
    # oracle executable and its conformance table, which serve models but
    # mirror no code themselves.
    ORACLE_FILES = %w[Oracle.lean Conformance.lean].freeze

    # Every Lean file of a package that is expected to be a model: all of them
    # except the oracle plumbing, anything under an Oracle/ directory, the
    # build output, and a plugin package's root file, which only imports its
    # models. Relative to the package's models_dir, as model names are.
    def model_files(root, manifest)
      dir = Pathname.new(root).join(manifest.models_dir)
      Dir.glob("**/*.lean", base: dir).reject do |file|
        parts = file.split("/")
        parts.include?(".lake") || parts[0...-1].include?("Oracle") || ORACLE_FILES.include?(parts.last) ||
          (!manifest.base.empty? && parts.size == 1)
      end.sort
    end

    # Lean files a manifest declares mirror no code (proof libraries, example
    # worlds, shared definitions), each with a note saying what it is.
    def infrastructure(root, manifest)
      Array(YAML.safe_load_file(Pathname.new(root).join(manifest.path))["infrastructure"])
    end

    def build_conformance(raw)
      return Conformance.pending if raw.nil?

      Conformance.new(mode: raw["mode"].to_s, oracle: raw["oracle"], spec: raw["spec"], domain: raw["domain"],
        reason: raw["reason"], note: raw["note"], declared: true)
    end

    def build_mirror(entry, mirror, manifest)
      named = mirror.slice("method", "constant", "function").compact
      raise ArgumentError, "#{manifest.path}: a #{entry.fetch('model')} mirror names exactly one of method:, constant: and function:" unless named.size == 1
      if named.key?("function")
        raise ArgumentError, "#{manifest.path}: function: mirrors are for Go and TypeScript, not #{mirror.fetch('path')}" if mirror.fetch("path").end_with?(".rb")
      else
        mirror.fetch("owner")
      end

      Mirror.new(model: entry.fetch("model"), path: mirror.fetch("path"), owner: mirror["owner"],
        method: named["method"], constant: named["constant"], function: named["function"], sha: mirror["sha"],
        base: manifest.base, models_dir: manifest.models_dir, manifest_path: manifest.path, scope: mirror["scope"])
    end

    # The hash of the method's (or constant's) source, or nil when it is not found.
    def current_sha(root, mirror)
      file = Pathname.new(root).join(mirror.source_path)
      source =
        if mirror.function then function_source(file, mirror.function)
        elsif mirror.constant then constant_source(file, mirror.owner, mirror.constant)
        else method_source(file, mirror.owner, mirror.method)
        end
      source && Digest::SHA256.hexdigest(source)[0, 16]
    end

    def method_source(file, owner, method)
      return nil unless file.file?

      singleton = method.start_with?("self.")
      name = method.delete_prefix("self.").to_sym
      found = find_def(Prism.parse(file.read(encoding: "UTF-8")).value, owner, name, singleton, nil)
      found&.slice
    end

    # A Go or TypeScript function, from its declaration to the end of its
    # body: `func name(` and `func (r T) name(` in Go; `function name(`,
    # `const name =` and `let name =` in TypeScript (and Go's `var name =`);
    # and `Class.method` for a method of a TypeScript class. Parameter lists
    # are skipped before looking for the body, so a destructured parameter is
    # not taken for it, and a `const` without a braced body ends at its `;` or
    # at the next line that is not indented past the declaration. Braces in
    # strings are counted too, which can only lengthen the hashed span.
    def function_source(file, name)
      return nil unless file.file?

      text = file.read(encoding: "UTF-8")
      klass, member = name.include?(".") ? name.split(".", 2) : [ nil, name ]
      quoted = Regexp.escape(member)
      if klass
        class_start = text =~ /^[ \t]*(?:export[ \t]+)?(?:default[ \t]+)?(?:abstract[ \t]+)?class[ \t]+#{Regexp.escape(klass)}\b/ or return nil
        modifiers = "(?:(?:public|private|protected|static|async|readonly|override|get|set)[ \\t]+)*"
        start = text.index(/^[ \t]*#{modifiers}#{quoted}[ \t]*[(<]/, class_start) or return nil
        return braced_span(text, start)
      end

      if (start = text =~ /^[ \t]*func[ \t]+(?:\([^)]*\)[ \t]*)?#{quoted}[ \t]*[(\[]/ ||
                  text =~ /^[ \t]*(?:export[ \t]+)?(?:default[ \t]+)?(?:async[ \t]+)?function\*?[ \t]+#{quoted}\b/)
        return braced_span(text, start)
      end

      start = text =~ /^[ \t]*(?:export[ \t]+)?(?:const|let|var)[ \t]+#{quoted}\b/ or return nil
      expression_span(text, start)
    end

    OPENERS = { "(" => ")", "[" => "]", "{" => "}" }.freeze

    # From a declaration through its parameter list(s) to the brace that closes
    # its body.
    def braced_span(text, start)
      position = start
      position += 1 while position < text.length && !"({".include?(text[position])
      # Skip every balanced parameter or result list before the body.
      while text[position] == "("
        position = matching_close(text, position) or return nil
        position += 1
        position += 1 while position < text.length && !"({".include?(text[position])
      end
      return nil unless text[position] == "{"

      close = matching_close(text, position) or return nil
      text[start..close]
    end

    # A `const`/`let`/`var` declaration: to the first `;` outside brackets, or
    # to the end of the last line indented past the declaration.
    def expression_span(text, start)
      indent = text[start..][/\A[ \t]*/].length
      depth = 0
      position = start
      while position < text.length
        char = text[position]
        depth += 1 if OPENERS.key?(char)
        depth -= 1 if OPENERS.value?(char)
        return text[start..position] if depth <= 0 && char == ";"
        if depth <= 0 && char == "\n"
          following = text[(position + 1)..].to_s.lines.first.to_s
          stripped = following.lstrip
          continues = following.length - following.lstrip.length > indent || stripped.start_with?(".", "?", ":", "+", "-", "|", "&")
          return text[start...position] unless continues && !stripped.empty?
        end
        position += 1
      end
      text[start..]
    end

    def matching_close(text, open)
      closer = OPENERS.fetch(text[open])
      depth = 0
      (open...text.length).each do |position|
        depth += 1 if text[position] == text[open]
        depth -= 1 if text[position] == closer
        return position if depth.zero?
      end
      nil
    end

    # The whole assignment `NAME = ...` directly inside the named class or module.
    def constant_source(file, owner, constant)
      return nil unless file.file?

      find_constant(Prism.parse(file.read(encoding: "UTF-8")).value, owner, constant.to_sym, nil)&.slice
    end

    def find_constant(node, owner, name, enclosing)
      return nil unless node.is_a?(Prism::Node)
      return node if node.is_a?(Prism::ConstantWriteNode) && node.name == name && enclosing == owner

      return nil if node.is_a?(Prism::DefNode)

      enclosing = enclosing_name(node, enclosing)

      node.compact_child_nodes.each do |child|
        found = find_constant(child, owner, name, enclosing)
        return found if found
      end
      nil
    end

    def find_def(node, owner, name, singleton, enclosing)
      return nil unless node.is_a?(Prism::Node)

      if node.is_a?(Prism::DefNode) && node.name == name && (node.receiver.is_a?(Prism::SelfNode)) == singleton && enclosing == owner
        return node
      end

      enclosing = enclosing_name(node, enclosing)
      node.compact_child_nodes.each do |child|
        found = find_def(child, owner, name, singleton, enclosing)
        return found if found
      end
      nil
    end

    BLOCK_CLASS_BUILDERS = %i[define new].freeze

    # The class or module a node opens for the code inside it: `class`,
    # `module`, and `Name = Data.define do ... end` style class builders.
    def enclosing_name(node, enclosing)
      return constant_name(node.constant_path) if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

      if node.is_a?(Prism::ConstantWriteNode) && node.value.is_a?(Prism::CallNode) &&
          BLOCK_CLASS_BUILDERS.include?(node.value.name) && node.value.block.is_a?(Prism::BlockNode)
        return node.name.to_s
      end

      enclosing
    end

    # The last segment of `Foo::Bar` or `Bar`.
    def constant_name(path) = path.slice.split("::").last

    # The mirrors whose recorded hash no longer matches their source.
    def stale(root)
      mirrors(root).reject { |mirror| mirror.sha && current_sha(root, mirror) == mirror.sha }
    end

    # How to check each stale model before recording new hashes: the
    # conformance spec that compares it with the Ruby, or nil for a model
    # without one (pending or none), which can only be reviewed by hand.
    # Keyed by the model's path.
    def conformance_checks(root, stale_mirrors)
      paths = stale_mirrors.map(&:model_path).uniq
      models(root).select { |entry| paths.include?(entry.model_path) }.to_h { |entry| [ entry.model_path, entry.spec_path ] }
    end

    # Rewrites every manifest with current hashes, keeping each file's own
    # leading comment. Returns the mirrors whose hash changed.
    def update!(root)
      manifests(root).flat_map { |manifest| update_manifest!(root, manifest) }
    end

    # Records each mirror's current hash. When every mirror already has a
    # `sha:` line, only those lines are rewritten, in place, so the hand-written
    # rest of the manifest (folded notes, comments) keeps its form; a manifest
    # with nothing to record is not written at all. Only a mirror with no hash
    # yet makes it dump the whole document.
    def update_manifest!(root, manifest)
      path = Pathname.new(root).join(manifest.path)
      raw = path.read(encoding: "UTF-8")
      data = YAML.safe_load(raw)
      return [] unless data["models"]
      changed = []
      shas = []
      missing = false
      data.fetch("models").each do |entry|
        entry.fetch("mirrors").each do |mirror|
          record = build_mirror(entry, mirror, manifest)
          sha = current_sha(root, record) || raise(ArgumentError, "#{record.label} not found")
          missing ||= !mirror.key?("sha")
          changed << record unless sha == mirror["sha"]
          mirror["sha"] = sha
          shas << sha
        end
      end
      return changed if changed.empty? && !missing

      in_place = !missing && rewrite_sha_lines(raw, shas)
      if in_place
        path.write(in_place)
      else
        leading = raw.lines.take_while { |line| line.start_with?("#") }.join
        path.write((leading.empty? ? header : leading) + data.to_yaml.delete_prefix("---\n"))
      end
      changed
    end

    SHA_LINE = /\A(\s+)sha: \S+\s*\z/

    # The `sha:` lines in document order are the mirrors' hashes in order; nil
    # when the counts disagree, so the caller falls back to a full dump.
    def rewrite_sha_lines(raw, shas)
      lines = raw.lines
      indexes = lines.each_index.select { |index| lines[index].chomp.match?(SHA_LINE) }
      return unless indexes.size == shas.size

      indexes.zip(shas).each do |index, sha|
        indent = lines[index][SHA_LINE, 1]
        lines[index] = "#{indent}sha: #{sha}\n"
      end
      lines.join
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
