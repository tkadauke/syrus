require "rails_helper"
require Rails.root.join("lib/syrus/formal_mirrors")
require Rails.root.join("lib/syrus/formal_coverage")

# A plugin's Lean models leave with the plugin (formal/PLUGINS.md). Each
# plugin keeps them in its own Lake package under plugins/<name>/formal/, with
# its own mirror manifests and coverage inventory. Deleting the plugin directory must
# leave every core formal check green, so core formal/ never names a plugin,
# and a plugin's models reach only core and the plugins it hard-depends on
# (deleting one of those deletes the dependent too).
RSpec.describe "Plugin formal packages" do
  let(:root) { Rails.root }
  let(:core_formal) { root.join("formal") }
  let(:packages) { Dir.glob(root.join("plugins/*/formal/lakefile.toml")).sort.map { |file| Pathname.new(file).dirname } }

  def plugin_dir_name(package) = package.parent.basename.to_s

  def lean_files(dir)
    Dir.glob(dir.join("**/*.lean")).reject { |file| file.include?("/.lake/") }.map { |file| Pathname.new(file) }
  end

  def imports(file) = file.read.scan(/^import\s+([A-Za-z0-9_.]+)/).flatten

  def library_name(package) = package.join("lakefile.toml").read[/\[\[lean_lib\]\]\s*\nname\s*=\s*"([^"]+)"/, 1]

  # Plugin directory name => hard dependencies, as plugin directory names.
  def hard_dependencies
    Syrus::PluginRegistry.restore(Syrus::PluginRegistry.boot_snapshot)
    manifests = Syrus::PluginRegistry.all_plugins
    dir_by_name = manifests.to_h { |manifest| [ manifest.name.to_s, manifest.plugin_root && File.basename(manifest.plugin_root.to_s) ] }
    manifests.each_with_object({}) do |manifest, deps|
      dir = dir_by_name[manifest.name.to_s] or next
      deps[dir] = Array(manifest.depends_on).filter_map { |name| dir_by_name[name.to_s] }
    end
  end

  it "has at least the local_backups pilot" do
    expect(packages.map { |package| plugin_dir_name(package) }).to include("local_backups")
  end

  it "keeps every plugin out of core formal/" do
    core_lean = lean_files(core_formal)
    foreign_imports = core_lean.flat_map do |file|
      imports(file).reject { |mod| mod.start_with?("SyrusModel", "Init", "Std", "Lean") }.map { |mod| "#{file.relative_path_from(root)} imports #{mod}" }
    end
    core_mirrors = Syrus::FormalMirrors.mirrors(root).select { |mirror| mirror.base.empty? }
    plugin_paths = core_mirrors.map(&:source_path).select { |path| path.start_with?("plugins/") }
    plugin_names = root.join("plugins").children.select(&:directory?).map { |dir| dir.basename.to_s }
    coverage = Dir.glob(core_formal.join("coverage/**/*.json")).map { |path| File.read(path) }.join
    named_in_coverage = plugin_names.select { |name| coverage.include?("plugins/#{name}/") }

    expect(foreign_imports).to be_empty, "core Lean models import a plugin's models:\n  #{foreign_imports.join("\n  ")}"
    expect(plugin_paths).to be_empty, "formal/mirrors.yml names plugin code; move those models into the plugin:\n  #{plugin_paths.join("\n  ")}"
    expect(named_in_coverage).to be_empty, "formal/coverage/coverage.json names plugin code (#{named_in_coverage.join(', ')}); move that area into the plugin"
    expect(core_formal.join("lakefile.toml").read).not_to include("plugins/")
  end

  it "keeps each plugin's mirrors inside the plugin" do
    escaping = Syrus::FormalMirrors.mirrors(root).reject { |mirror| mirror.base.empty? }.filter_map do |mirror|
      plugin = root.join(mirror.base).expand_path
      source = root.join(mirror.source_path).expand_path
      model = root.join(mirror.model_path).expand_path
      inside = [ source, model ].all? { |path| path.to_s.start_with?("#{plugin}/") }
      "#{mirror.base}: #{mirror.label}" unless inside
    end

    expect(escaping).to be_empty, "a plugin's mirrors.yml may only name its own code and models:\n  #{escaping.join("\n  ")}"
  end

  it "builds each plugin package on the core toolchain and core package" do
    pin = core_formal.join("lean-toolchain").read.strip
    problems = packages.flat_map do |package|
      name = plugin_dir_name(package)
      lakefile = package.join("lakefile.toml").read
      [
        ("#{name}: lean-toolchain differs from formal/lean-toolchain" unless package.join("lean-toolchain").file? && package.join("lean-toolchain").read.strip == pin),
        ("#{name}: lakefile must require syrus_model at ../../../formal" unless lakefile.match?(/name\s*=\s*"syrus_model"\s*\npath\s*=\s*"\.\.\/\.\.\/\.\.\/formal"/)),
        ("#{name}: lakefile names no lean_lib" unless library_name(package)),
        ("#{name}: .lake/ must be ignored" unless package.join(".gitignore").file? && package.join(".gitignore").read.include?("/.lake/"))
      ].compact
    end

    expect(problems).to be_empty, problems.join("\n")
  end

  it "lets a plugin's models import only core and the plugins it hard-depends on" do
    libraries = packages.to_h { |package| [ library_name(package), plugin_dir_name(package) ] }
    deps = hard_dependencies
    violations = packages.flat_map do |package|
      name = plugin_dir_name(package)
      own = library_name(package)
      lean_files(package).flat_map do |file|
        imports(file).filter_map do |mod|
          root_module = mod.split(".").first
          next if root_module == own || %w[SyrusModel Init Std Lean].include?(root_module)

          owner = libraries[root_module]
          if owner.nil?
            "#{file.relative_path_from(root)} imports #{mod}, which no package provides"
          elsif !Array(deps[name]).include?(owner)
            "#{file.relative_path_from(root)} imports #{mod} from #{owner}, which #{name} does not hard-depend on (depends_on)"
          end
        end
      end
    end

    expect(violations).to be_empty, violations.join("\n")
  end

  it "keeps plugin coverage areas and items distinct from core and each other" do
    core = Syrus::FormalCoverage.load(core_formal.join("coverage"))
    seen_areas = core["areas"].map { |area| area["id"] }
    seen_items = core["items"].map { |item| item["id"] }
    problems = []
    coverage_sources = Dir.glob(root.join("plugins/*/formal/coverage.json")) +
      Dir.glob(root.join("plugins/*/formal/coverage/index.json")).map { |index| File.dirname(index) }
    coverage_sources.sort.each do |source|
      plugin = Syrus::FormalCoverage.load(source)
      name = Pathname.new(source).parent.parent.basename.to_s
      if File.file?(source)
        item_files = Dir.glob(Pathname.new(source).parent.join("coverage/items/*.json")).sort
        split_items = item_files.map { |path| JSON.parse(File.read(path)) }
        item_files.zip(split_items).each do |path, item|
          problems << "#{name}: item file #{path} does not match its id" unless item["id"] == File.basename(path, ".json")
        end
        plugin["items"] = plugin.fetch("items", []) + split_items
      end
      own_areas = plugin.fetch("areas", []).map { |area| area["id"] }
      problems += (own_areas & seen_areas).map { |id| "#{name}: area #{id} already exists" }
      plugin.fetch("items", []).each do |item|
        problems << "#{name}: item #{item['id']} already exists" if seen_items.include?(item["id"])
        problems << "#{name}: item #{item['id']} is in area #{item['area']}, not one of its own" unless own_areas.include?(item["area"])
      end
      seen_areas += own_areas
      seen_items += plugin.fetch("items", []).map { |item| item["id"] }
    end

    expect(problems).to be_empty, problems.join("\n")
  end

  it "keeps each split plugin coverage item's id aligned with its file name" do
    item_files = Dir.glob(root.join("plugins/*/formal/coverage/items/*.json"))

    expect(item_files).to all(satisfy do |file|
      JSON.parse(File.read(file)).fetch("id") == File.basename(file, ".json")
    end)
  end
end
