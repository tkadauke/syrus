require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "Plugin source boundaries" do
  subject(:audit) { Admin::PluginSourceBoundaryAudit.new }

  it "finds every bundled plugin manifest" do
    # A plugin is a Ruby gem; the gemspec is what makes it one. A directory may
    # instead hold only a Go CLI module (plugins/<name>/cli) ahead of the Ruby
    # extraction, which has no manifest for the audit to find.
    gem_dirs = Rails.root.join("plugins").children.select(&:directory?).select do |dir|
      Dir.glob(dir.join("*.gemspec").to_s).any?
    end.map { |dir| dir.basename.to_s }

    expect(audit.bundled_manifests.map(&:dir_name)).to match_array(gem_dirs)
  end

  it "declares only installed bundled plugin dependencies" do
    missing = audit.missing_dependencies.map do |source, dependency|
      "#{source} depends_on #{dependency}, but no bundled plugin manifest declares that name"
    end

    expect(missing).to eq([])
  end

  it "does not treat an optional dependency as a removal-forcing one" do
    # optionally_depends_on ends in "depends_on"; a naive scan folded the two
    # together and dragged optional dependents out with their provider.
    skip "test_insights is not installed" unless audit.bundled_manifest_names.include?("test_insights")

    removed = audit.removed_plugin_names_for("global_search")

    expect(removed).to include("global_search")
    expect(removed).not_to include("test_insights")
  end

  it "has an acyclic plugin dependency graph" do
    cycles = audit.graph.cycles.map { |cycle| cycle.join(" -> ") }

    expect(cycles).to eq([])
  end

  it "does not assign shared MCP and permission adapter contracts to a plugin that implements them" do
    coworkers = audit.bundled_manifests.find { |manifest| manifest.name == "coworkers" }

    expect(coworkers.constants).not_to include("Mcp::Tools")
    expect(coworkers.constants).not_to include("Mcp::Tools::DiscoverCoworkerCapabilitiesTool")
    expect(coworkers.constants).not_to include("Permissions::CoworkerPermissionRequest")
    expect(coworkers.constants).to include("PendingActions::CoworkerToolCall")
  end

  it "reuses compiled per-plugin matchers across source lines" do
    manifest = audit.bundled_manifests.first

    expect(audit.send(:gem_pattern_for, manifest)).to equal(audit.send(:gem_pattern_for, manifest))
    expect(audit.send(:constant_pattern_for, manifest)).to equal(audit.send(:constant_pattern_for, manifest))
    expect(audit.send(:frontend_dir_pattern_for, manifest)).to equal(audit.send(:frontend_dir_pattern_for, manifest))
  end

  it "only runs syntax-specific matchers for lines that can match them" do
    manifest = audit.bundled_manifests.find { |candidate| candidate.name == "coworkers" }

    expect(audit).not_to receive(:gem_pattern_for)
    expect(audit).not_to receive(:require_pattern_for)
    expect(audit).not_to receive(:resolved_constant_pattern_for)

    reason = audit.send(:reference_reason, "Coworkers::Coworker.call\n", "Coworkers::Coworker.call\n", manifest)

    expect(reason).to eq("plugin-owned constant Coworkers::Coworker")
  end

  it "puts a token pattern's prefix and suffix around whichever token matched" do
    pattern = Admin::PluginSourceBoundaryAudit.token_pattern(%w[Gizmo Gizmo::Gear GizmoTools Widget], prefix: /\b/, suffix: /\b/)

    expect([ "Gizmo.call", "Gizmo::Gear.new", "x = GizmoTools", "Outer::Widget" ].grep_v(pattern)).to eq([])
    expect([ "MyGizmoToolsX", "Widgets.call", "XGizmo", "Gizm.call" ].grep(pattern)).to eq([])
  end

  it "keeps syntax-specific matching for gem, require, and dynamically resolved constant references" do
    manifest = audit.bundled_manifests.find { |candidate| candidate.name == "coworkers" }
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      root.join("app/services").mkpath
      root.join("app/services/probe.rb").write(<<~RUBY)
        gem "#{manifest.gem_name}"
        require "coworkers"
        "Coworkers::Coworker".constantize
      RUBY
      File.symlink(Rails.root.join("plugins"), root.join("plugins"))

      findings = Admin::PluginSourceBoundaryAudit.new(root: root).core_violations.select { |v| v.target == manifest.name }
      expect(findings).to include(
        have_attributes(line: 1, reason: "plugin gem name"),
        have_attributes(line: 2, reason: "plugin library require"),
        have_attributes(line: 3, reason: "plugin constant resolved by name")
      )
    end
  end

  # The two whole-tree scans below are the slowest examples in the suite --
  # 44.6s and 31.5s measured in production, 76s of a 40-minute suite from two
  # examples -- because each reads every tracked source file and matches every
  # line against every bundled manifest.
  #
  # They are also the one assertion here that a dedicated grader already makes:
  # `plugin-boundaries` runs bin/check-plugin-boundaries, required in review,
  # landing and ci, with its own 5-minute budget. Paying the scan a third time
  # inside the landing-path suite buys nothing the gate does not already block
  # on, so these run in the ci phase as a backstop and the fast suite skips
  # them. Everything else in this file -- manifest discovery, the dependency
  # graph, optional-dependency handling, the untracked-file regression -- is
  # cheap, is NOT covered by that script, and still runs everywhere.
  it "keeps core code behind plugin extension boundaries", :ci_only do
    expect(audit.core_violations.map(&:message)).to eq([])
  end

  # Vite entry bundles are gitignored but present for anyone who has run a
  # frontend build, and their minified contents match short plugin names.
  # Scanning it turned a clean checkout into a failing audit.
  #
  # This used to write the fixture into the real app/services and delete it in
  # an ensure block. The audit only skips comment-only lines, so the fixture had
  # to be executable code -- and `SyrusDev::SqlExplain.call` at the top level of
  # a file under an autoload path is a landmine for every other process: any
  # Rails boot that eager-loaded while it existed ran it and died on
  # "missing keyword: :sql", and any spec globbing app/ raced its deletion and
  # died on ENOENT. Both showed up as unrelated failures in parallel runs and
  # in CI. Build the checkout the audit looks at instead, so nothing is ever
  # written into the tree the rest of the suite is reading.
  it "ignores untracked files under the core roots", :requires_git_checkout do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      services = root.join("app/services")
      services.mkpath
      services.join("tracked_core_file.rb").write("Rails.logger.info('ok')\n")
      services.join("quoted_plugin_name.rb").write("Rails.logger.info('SyrusDev is optional')\n")
      services.join("untracked_core_file.rb").write("SyrusDev::SqlExplain.call(sql: 'select 1')\n")
      # The audit reads manifests from <root>/plugins; point that at the real
      # ones so SyrusDev is a plugin it actually knows about.
      File.symlink(Rails.root.join("plugins").to_s, root.join("plugins").to_s)

      Open3.capture2("git", "-C", dir, "init", "-q")
      Open3.capture2("git", "-C", dir, "add", "app/services/tracked_core_file.rb", "app/services/quoted_plugin_name.rb")

      audit = Admin::PluginSourceBoundaryAudit.new(root: root)
      expect(audit.core_violations).to eq([])

      # ...and the file is skipped for being untracked, not because the scan
      # found nothing to match. Tracking it surfaces the same reference.
      Open3.capture2("git", "-C", dir, "add", "app/services/untracked_core_file.rb")
      tracked_audit = Admin::PluginSourceBoundaryAudit.new(root: root)
      expect(tracked_audit.core_violations.map(&:path)).to include("app/services/untracked_core_file.rb")
    end
  end

  # Regression: pr_open's post-rebase validation ran this audit in a checkout
  # where `git ls-files` was unavailable, so it fell back to scanning every
  # file -- including the minified Vite bundles an earlier grader built into
  # app/assets/builds -- and failed the stack rebase on "core references
  # connected_accounts" inside a digested bundle.
  it "never scans compiled build output, even when the git index is unavailable" do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      builds = root.join("app/assets/builds")
      builds.mkpath
      builds.join("spa-SyrusDevPanel-abc123.digested.js").write("import{x}from\"./a.js\";SyrusDev::SqlExplain.call(sql)\n")
      services = root.join("app/services")
      services.mkpath
      services.join("core_file.rb").write("SyrusDev::SqlExplain.call(sql: 'select 1')\n")
      File.symlink(Rails.root.join("plugins").to_s, root.join("plugins").to_s)

      paths = Admin::PluginSourceBoundaryAudit.new(root: root).core_violations.map(&:path)

      expect(paths).to include("app/services/core_file.rb")
      expect(paths).not_to include(start_with("app/assets/builds/"))
    end
  end

  # The plugin-deletion pilot planted one dependency of each kind and compared
  # this scan with the real deletion run: a core `require` of a plugin's
  # library and a plugin constant resolved from a string both failed the
  # reduced boot (LoadError, NameError) while the scan called the core clean.
  # A quoted plugin name that is not resolved stays allowed.
  it "flags a core require of a plugin library and a plugin constant resolved by name" do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      root.join("config/initializers").mkpath
      root.join("config/initializers/probe.rb").write("require \"coworkers\"\n")
      root.join("app/services").mkpath
      root.join("app/services/resolve_probe.rb").write("PROBE = \"Coworkers::Coworker\".constantize\n")
      root.join("app/services/const_get_probe.rb").write("PROBE = Object.const_get(\"Coworkers::Coworker\")\n")
      root.join("app/services/log_probe.rb").write("Rails.logger.info(\"Coworkers is optional\")\n")
      root.join("app/services/soft_probe.rb").write("PROBE = \"Coworkers::Coworker\".safe_constantize\n")
      File.symlink(Rails.root.join("plugins").to_s, root.join("plugins").to_s)

      findings = Admin::PluginSourceBoundaryAudit.new(root: root).core_violations.select { |v| v.target == "coworkers" }

      expect(findings).to include(
        have_attributes(path: "config/initializers/probe.rb", reason: "plugin library require"),
        have_attributes(path: "app/services/resolve_probe.rb", reason: "plugin constant resolved by name"),
        have_attributes(path: "app/services/const_get_probe.rb", reason: "plugin constant resolved by name")
      )
      expect(findings.map(&:path)).not_to include("app/services/log_probe.rb", "app/services/soft_probe.rb")
    end
  end

  it "treats shared frontend test-support modules as test code", :requires_git_checkout do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      support = root.join("app/frontend/test/app")
      support.mkpath
      support.join("fixture.ts").write("const c = { component: \"whiteboard/WhiteboardTab\" }\n")
      File.symlink(Rails.root.join("plugins").to_s, root.join("plugins").to_s)
      Open3.capture2("git", "-C", dir, "init", "-q")
      Open3.capture2("git", "-C", dir, "add", "app/frontend/test/app/fixture.ts")

      expect(Admin::PluginSourceBoundaryAudit.new(root: root).core_violations).to eq([])

      # Outside app/frontend/test the same line is still a core violation.
      other = root.join("app/frontend/lib")
      other.mkpath
      other.join("fixture.ts").write("const c = { component: \"whiteboard/WhiteboardTab\" }\n")
      Open3.capture2("git", "-C", dir, "add", "app/frontend/lib/fixture.ts")
      expect(Admin::PluginSourceBoundaryAudit.new(root: root).core_violations.map(&:path)).to include("app/frontend/lib/fixture.ts")
    end
  end

  # Same reasoning as core_violations above: the dedicated plugin-boundaries
  # grader is the gate, and this scan is O(manifests squared x files).
  it "allows plugin-to-plugin references only through declared dependencies", :ci_only do
    expect(audit.plugin_violations.map(&:message)).to eq([])
  end
end
