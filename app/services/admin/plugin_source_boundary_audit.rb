require "open3"

module Admin
  class PluginSourceBoundaryAudit
    Manifest = Data.define(:name, :dir_name, :path, :depends_on, :constants, :gem_name, :require_roots) do
      def initialize(name:, dir_name:, path:, depends_on:, constants:, gem_name:, require_roots: [])
        super
      end
    end
    Violation = Data.define(:source, :target, :path, :line, :evidence, :reason) do
      def message
        "#{path}:#{line}: #{source} references #{target} (#{reason}): #{evidence.strip}"
      end
    end
    ReferenceMatcher = Data.define(:frontend_dir_pattern, :gem_pattern, :constant_pattern) do
      def candidate?(line, unquoted_line:)
        return true if line.include?("plugins/")
        return true if frontend_module_key_candidate?(line)
        return true if gem_pattern&.match?(line)
        # A library require, or a quoted constant that is resolved: the
        # per-plugin rules in reference_reason decide.
        return true if line.match?(/\brequire\b|constantize|const_get/)
        return false unless line.match?(/[A-Z]/)

        constant_pattern&.match?(unquoted_line)
      end

      private

      def frontend_module_key_candidate?(line)
        return false unless frontend_dir_pattern
        return false unless line.match?(/component|route|workspace|sidebar/i)

        frontend_dir_pattern.match?(line)
      end
    end

    CORE_ROOTS = %w[app lib config bin].freeze
    # Compiled output, never committed source. Skipped even when the git index
    # is unavailable and the audit falls back to scanning every file.
    BUILD_OUTPUT_DIRS = %w[app/assets/builds/].freeze
    SOURCE_EXTENSIONS = %w[.rb .rake .erb .ts .tsx .js .jsx].freeze
    COMMENT_ONLY = /\A\s*(#|\/\/)/

    # Constants installed into core extension namespaces are callable adapter
    # contracts rather than plugin namespaces. Their implementations may move
    # with a bundled plugin while generic core dispatch is migrated separately.
    SHARED_EXTENSION_CONSTANTS = %w[
      Mcp::CoworkerToolCatalog
      Mcp::Tools::CoworkerObservabilityAuthorization
      Mcp::Tools::CoworkerRepositoryAccess
      Mcp::Tools::DiscoverCoworkerCapabilitiesTool
      Mcp::Tools::RequestPermissionRevocationTool
      Mcp::Tools::SurrenderPermissionLeaseTool
      Permissions::CoworkerActions
      Permissions::CoworkerAuthorizationRequest
      Permissions::CoworkerCapabilityDiscovery
      Permissions::CoworkerDefaultPolicy
      Permissions::CoworkerPermissionRequest
    ].freeze

    # Narrow exceptions where core is intentionally probing an optional plugin
    # behind a constant-defined guard. These keep optionality because the files
    # still parse and boot when the plugin gem is physically absent.
    GUARDED_CORE_CONSTANTS = {
      "app/services/agent_environment_snapshot.rb" => %w[DesignDocs],
      "app/services/prompts/chat_system.rb" => %w[DesignDocs],
      "app/services/mcp/sidecar.rb" => %w[SyrusBrowser]
    }.freeze

    # Framework-level extension boundaries that must mention plugin paths or
    # component keys in order to discover installed plugin assets.
    CORE_PATH_EXCEPTIONS = [
      %r{\Aapp/frontend/plugin(AdminPages|SidebarPages|WorkspaceTabs|SlugPreviewCards|RuntimeSessionViews)\.tsx\z},
      %r{\Aapp/frontend/pluginAgentProviderConnectPanels\.tsx\z},
      %r{\Aapp/frontend/pluginArtifactRenderers\.tsx\z},
      # The lazy route table split out of App.tsx carries App.tsx's one
      # hard-coded plugin route; App.tsx itself no longer names a plugin.
      %r{\Aapp/frontend/routes/routeChunks\.ts\z},
      %r{\Aapp/frontend/routes/chat/WorkspacePanels\.tsx\z},
      %r{\Aapp/frontend/routes/chat/workspaceTabs\.ts\z},
      %r{\Aapp/services/admin/plugin_source_boundary_audit\.rb\z},
      %r{\Aapp/services/skills/},
      %r{\Aconfig/application\.rb\z},
      %r{\Alib/generators/syrus/plugin/},
      %r{\Abin/plugin-boundary-audit\z}
    ].freeze

    # Existing bundled-provider setup flows still import plugin frontend modules
    # directly. They are kept explicit so the prototype does not hide the
    # remaining source-tree optionality work; the physical-removal script is the
    # stronger check that will continue to expose these if the plugin is removed.
    LEGACY_FRONTEND_IMPORT_EXCEPTIONS = [
      %r{\Aapp/frontend/components/ConfigureAgentModal\.tsx\z},
      %r{\Aapp/frontend/components/credentials/CredentialCard\.tsx\z}
    ].freeze

    # A pattern for any of tokens, with prefix before and suffix after
    # whichever token matched.
    def self.token_pattern(tokens, prefix: nil, suffix: nil)
      return if tokens.empty?

      Regexp.new("#{prefix}(?:#{alternation_source(tokens)})#{suffix}")
    end

    # Every token as one alternation, factored on the prefixes the tokens
    # share. As a flat union of the eighteen hundred plugin constants, the
    # regex engine tried each one at every position of every scanned line,
    # which was most of what a whole-tree audit cost; the factored form
    # matches the same strings several times faster.
    def self.alternation_source(tokens)
      trie = {}
      tokens.each do |token|
        token.each_char.inject(trie) { |node, char| node[char] ||= {} }[:end] = true
      end
      factored_source(trie)
    end

    def self.factored_source(node)
      branches = node.except(:end).map { |char, child| Regexp.escape(char) + factored_source(child) }
      return "" if branches.empty?

      body = branches.one? ? branches.first : "(?:#{branches.join("|")})"
      node.key?(:end) ? "(?:#{body})?" : body
    end
    private_class_method :alternation_source, :factored_source

    def self.bundled_manifests(root: Rails.root)
      new(root: root).bundled_manifests
    end

    def initialize(root: Rails.root, manifests: nil)
      @root = Pathname.new(root)
      @manifests = manifests
    end

    def bundled_manifests
      @bundled_manifests ||= plugin_dirs.filter_map { |dir| manifest_for(dir) }.sort_by(&:name)
    end

    def bundled_manifest_names
      bundled_manifests.map(&:name)
    end

    def bundled_gem_paths
      bundled_manifests.to_h { |manifest| [ manifest.name, manifest.path ] }
    end

    def missing_dependencies
      names = bundled_manifest_names.to_set
      bundled_manifests.flat_map do |manifest|
        manifest.depends_on.reject { |dependency| names.include?(dependency) }.map do |dependency|
          [ manifest.name, dependency ]
        end
      end
    end

    def graph
      @graph ||= Admin::PluginDependencyGraph.new(graph_manifests)
    end

    def core_violations
      manifests = bundled_manifests
      scan_files(core_source_files, manifests).flat_map do |path, line_number, line, unquoted_line|
        relative_path = relative(path)
        manifests.filter_map do |manifest|
          reason = reference_reason(line, unquoted_line, manifest)
          next unless reason
          next if allowed_core_reference?(path, relative_path, manifest, line)

          Violation.new(
            source: "core",
            target: manifest.name,
            path: relative_path,
            line: line_number,
            evidence: line,
            reason: reason
          )
        end
      end
    end

    def plugin_violations
      manifests = bundled_manifests

      manifests.flat_map do |source_manifest|
        allowed_targets = graph.dependencies_for(source_manifest.name).to_set
        scan_files(plugin_source_files_under(source_manifest.path), manifests).flat_map do |path, line_number, line, unquoted_line|
          manifests.filter_map do |target_manifest|
            next if target_manifest.name == source_manifest.name
            next if allowed_targets.include?(target_manifest.name)

            reason = reference_reason(line, unquoted_line, target_manifest)
            next unless reason

            Violation.new(
              source: source_manifest.name,
              target: target_manifest.name,
              path: relative(path),
              line: line_number,
              evidence: line,
              reason: reason
            )
          end
        end
      end
    end

    def removed_plugin_names_for(plugin_name)
      name = plugin_name.to_s
      return [] unless bundled_manifest_names.include?(name)

      [ name, *graph.dependents_for(name) ].uniq
    end

    private

    attr_reader :root

    def graph_manifests
      return @manifests if @manifests

      bundled_manifests.map do |manifest|
        Syrus::Plugin::Manifest.new(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: manifest.name,
          version: "0.0.0",
          provides: {},
          metadata: {},
          depends_on: manifest.depends_on
        )
      end
    end

    def plugin_dirs
      Syrus::PluginRoots.new(application_root: root).plugin_directories
    end

    def manifest_for(dir)
      manifest_files = Dir.glob(dir.join("lib/**/*.rb").to_s).sort
      source_files = Dir.glob(dir.join("{app,lib}/**/*.rb").to_s).sort
      source = manifest_files.map { |file| File.read(file) }.join("\n")
      name = source[/^\s*syrus_plugin\s+["']([^"']+)["']/, 1] ||
             source[/Syrus::PluginRegistry\.register\(\s*name:\s*["']([^"']+)["']/m, 1]
      return unless name

      Manifest.new(
        name: name,
        dir_name: dir.basename.to_s,
        path: relative(dir),
        # Lookbehind so optionally_depends_on: is not read as a hard dependency --
        # an optional dependent must survive its provider's removal, which is the
        # whole point of the audit.
        # Both spellings: the manifest keyword argument, and the plugin API's
        # `depends_on [ "x" ]` setter.
        depends_on: source.scan(/(?<!optionally_)depends_on:?\s*\[(.*?)\]/m).flat_map { |match| match.first.scan(/["']([^"']+)["']/).flatten }.uniq,
        constants: owned_constants(dir, source_files),
        gem_name: gem_name_for(dir),
        require_roots: require_roots_for(dir)
      )
    end

    # The names a `require` reaches the plugin's library by: its top-level
    # lib/ files and directories (lib/coworkers.rb, lib/coworkers/...).
    def require_roots_for(dir)
      Dir.children(dir.join("lib").to_s).filter_map do |entry|
        next if entry == "tasks"

        entry.delete_suffix(".rb") if entry.end_with?(".rb") || dir.join("lib", entry).directory?
      end.uniq
    rescue Errno::ENOENT
      []
    end

    def gem_name_for(dir)
      gemspec = Dir.glob(dir.join("*.gemspec").to_s).first
      return dir.basename.to_s unless gemspec

      File.basename(gemspec, ".gemspec")
    end

    def owned_constants(dir, files)
      (path_derived_constants(dir, files) + explicit_constants(files)).uniq.reject do |constant|
        shared_extension_namespace?(constant)
      end
    end

    def path_derived_constants(dir, files)
      files.filter_map do |file|
        relative_file = Pathname.new(file).relative_path_from(dir).to_s
        next if relative_file.match?(%r{\Alib/[^/]+\.rb\z})

        relative_file = relative_file.sub(%r{\A(app/(controllers|jobs|models|policies|services)/|lib/)}, "")
        next unless relative_file.end_with?(".rb")

        relative_file.delete_suffix(".rb").camelize
      end
    end

    def explicit_constants(files)
      files.flat_map do |file|
        relative_file = relative(file)
        File.readlines(file).filter_map do |line|
          constant = line[/\A\s*(?:module|class)\s+([A-Z][A-Za-z0-9_:]*)\b/, 1]
          next unless constant
          next unless constant.include?("::") || relative_file.match?(%r{\Aplugins/[^/]+/lib/[^/]+\.rb\z})
          next if shared_extension_namespace?(constant)

          constant
        end
      end
    end

    def shared_extension_namespace?(constant)
      return true if SHARED_EXTENSION_CONSTANTS.include?(constant)

      %w[
        AgentProviders
        Api
        ChatProviders
        Filters
        InputSources
        Job
        Mcp::Tools
        SourceControl
      ].include?(constant)
    end

    def core_source_files
      CORE_ROOTS.flat_map do |dir|
        source_files_under(dir)
      end.reject { |path| test_source?(relative(path), path) }
    end

    def plugin_source_files_under(path)
      source_files_under(path).reject do |candidate|
        test_source?(relative(candidate), candidate)
      end
    end

    # Specs, *.test.ts(x) files, and shared frontend test-support modules
    # (app/frontend/test/**) may name plugin fixtures without being core code.
    def test_source?(rel, path)
      rel.include?("/spec/") || rel.include?("app/frontend/test/") || path.basename.to_s.end_with?(".test.ts", ".test.tsx")
    end

    def source_files_under(path)
      absolute = root.join(path)
      return [] unless absolute.exist?

      if absolute.file?
        [ absolute ]
      else
        Dir.glob(absolute.join("**/*").to_s)
           .map { |candidate| Pathname.new(candidate) }
           .select { |candidate| candidate.file? && SOURCE_EXTENSIONS.include?(candidate.extname) }
           .reject { |candidate| build_output?(candidate) }
           .select { |candidate| tracked?(candidate) }
      end
    end

    # The audit is a check on committed source, so untracked files are out of
    # scope. Without this, any developer who has run a frontend build gets a
    # false positive from the minified bundle in app/assets/builds (gitignored,
    # and full of substrings that look like short plugin names).
    #
    # bin/plugin-boundary-audit runs against a `git archive HEAD` copy that has
    # no .git directory, so an unavailable index means "scan everything" rather
    # than "scan nothing".
    def build_output?(candidate)
      rel = relative(candidate)
      BUILD_OUTPUT_DIRS.any? { |dir| rel.start_with?(dir) }
    end

    def tracked?(candidate)
      return true if tracked_paths.nil?

      tracked_paths.include?(relative(candidate))
    end

    def tracked_paths
      return @tracked_paths if defined?(@tracked_paths)

      @tracked_paths = begin
        GitRunner.new.run("ls-files", "-z", chdir: root.to_s).split("\0").to_set
      rescue StandardError
        nil
      end
    end

    def scan_files(paths, manifests)
      reference_matcher = reference_matcher_for(manifests)

      paths.flat_map do |path|
        File.readlines(path).each_with_index.filter_map do |line, index|
          next if line.match?(COMMENT_ONLY)
          unquoted_line = line.gsub(/"[^"]*"|'[^']*'/, "")
          next unless reference_matcher.candidate?(line, unquoted_line: unquoted_line)

          [ path, index + 1, line, unquoted_line ]
        end
      end
    end

    def reference_matcher_for(manifests)
      frontend_dir_tokens = manifests.map { |manifest| "#{manifest.dir_name}/" }.compact.uniq.reject(&:blank?)
      gem_tokens = manifests.filter_map(&:gem_name).uniq.reject(&:blank?)
      constant_tokens = manifests.flat_map(&:constants).uniq.reject(&:blank?)

      ReferenceMatcher.new(
        frontend_dir_pattern: pattern_for(frontend_dir_tokens),
        gem_pattern: pattern_for(gem_tokens, prefix: /gem\s+["']/, suffix: /["']/),
        constant_pattern: pattern_for(constant_tokens)
      )
    end

    def pattern_for(tokens, prefix: nil, suffix: nil) = self.class.token_pattern(tokens, prefix:, suffix:)

    def reference_reason(line, unquoted_line, manifest)
      return "plugin source path" if line.include?("plugins/#{manifest.dir_name}/")
      return "plugin frontend module key" if frontend_module_key_reference?(line, manifest)
      return "plugin gem name" if line.include?("gem") && gem_pattern_for(manifest)&.match?(line)
      # The plugin-deletion pilot: both of these fail the reduced boot
      # (LoadError, NameError), and neither shows up as a bare constant.
      if line.include?("require") && require_pattern_for(manifest)&.match?(line)
        return "plugin library require"
      end
      dynamic_resolution = line.include?("constantize") || line.include?("const_get")
      if dynamic_resolution && resolved_constant_pattern_for(manifest)&.match?(line)
        return "plugin constant resolved by name"
      end

      return nil unless constant_pattern_for(manifest)&.match?(unquoted_line)

      constant = manifest.constants.find { |name| unquoted_line.match?(/\b#{Regexp.escape(name)}\b/) }
      return "plugin-owned constant #{constant}" if constant

      nil
    end

    def constant_pattern_for(manifest)
      @constant_patterns ||= {}
      @constant_patterns[manifest.name] ||= begin
        tokens = manifest.constants.uniq.reject(&:blank?)
        pattern_for(tokens, prefix: /\b/, suffix: /\b/)
      end
    end

    def gem_pattern_for(manifest)
      return if manifest.gem_name.blank?

      @gem_patterns ||= {}
      @gem_patterns[manifest.name] ||= /gem\s+["']#{Regexp.escape(manifest.gem_name)}["']/
    end

    def require_pattern_for(manifest)
      roots = Array(manifest.require_roots).reject(&:blank?)
      return if roots.empty?

      @require_patterns ||= {}
      @require_patterns[manifest.name] ||=
        /\brequire(?:_dependency)?\s*\(?\s*["'](?:#{Regexp.union(roots).source})(?:\/[^"']*)?["']/
    end

    # A quoted plugin constant resolved in a way that raises when the plugin is
    # gone: "X".constantize, const_get("X"). "X".safe_constantize returns nil
    # instead, which is how core and plugins reach an optional plugin on
    # purpose, so it stays allowed, as does a quoted name that is only printed.
    def resolved_constant_pattern_for(manifest)
      tokens = manifest.constants.uniq.reject(&:blank?)
      return if tokens.empty?

      @resolved_constant_patterns ||= {}
      @resolved_constant_patterns[manifest.name] ||= begin
        name = "(?:::)?(?:#{Regexp.union(tokens).source})(?:::[A-Z]\\w*)*"
        /["']#{name}["']\s*\.\s*constantize\b|const_get\(\s*["']#{name}["']/
      end
    end

    def frontend_dir_pattern_for(manifest)
      @frontend_dir_patterns ||= {}
      @frontend_dir_patterns[manifest.name] ||= /(?<![A-Za-z0-9_])#{Regexp.escape(manifest.dir_name)}\//
    end

    def frontend_module_key_reference?(line, manifest)
      return false unless line.match?(/component|route|workspace|sidebar/i)

      frontend_dir_pattern_for(manifest).match?(line)
    end

    def allowed_core_reference?(path, relative_path, manifest, line)
      return true if CORE_PATH_EXCEPTIONS.any? { |pattern| relative_path.match?(pattern) }
      return true if LEGACY_FRONTEND_IMPORT_EXCEPTIONS.any? { |pattern| relative_path.match?(pattern) } && line.include?("@plugins/")

      guarded = GUARDED_CORE_CONSTANTS.fetch(relative_path, [])
      guarded.any? do |constant|
        manifest.constants.include?(constant) &&
          line.match?(/\b#{Regexp.escape(constant)}\b/) &&
          File.read(path).match?(/defined\?\(#{Regexp.escape(constant)}(?:::|\))/)
      end
    end

    def relative(path)
      Pathname.new(path).relative_path_from(root).to_s
    end
  end
end
