require "json"
require "shellwords"

module Ios
  # Expands `deploy: { type: ios_beta }` (alias `zealot_ios`) into the commands
  # that build signed iOS and/or macOS archives and deliver them to a
  # destination: an ad-hoc Zealot release or TestFlight. Expansion is pure data:
  # the commit, branch, CI link and previous upload are only known when the
  # deploy runs, so the commands read them from git and from
  # `SYRUS_DEPLOY_*` environment variables, and every secret arrives as an
  # environment variable or file path the credential store injects. Nothing
  # secret appears in the commands, the plan or `.syrus.yml`.
  class BetaDeployType
    SETTINGS_PLUGIN = "ios".freeze
    CAPABILITIES = { "os" => "macos" }.freeze
    # A cold Release archive of a mid-sized app plus export and upload, per platform.
    DEFAULT_TIMEOUT_MINUTES = 60
    DERIVED_DATA = ".syrus/DerivedData".freeze
    OUTPUT_DIR = "build/syrus".freeze
    BASE_KEYS = %w[type mode run allow_unapproved min_interval_minutes project workspace scheme
      bundle_id_suffix display_name_suffix destination platforms configuration build_settings build_number
      expected_bundle_id before].freeze
    BUILD_NUMBER_SOURCES = %w[commit_count project].freeze
    CONFIGURATION_PATTERN = /\A[A-Za-z0-9._\- ]+\z/
    SETTING_NAME_PATTERN = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    BUNDLE_ID_PATTERN = /\A[A-Za-z0-9.\-]+\z/
    # Settings the plugin owns; a `build_settings` entry for one is a parse error.
    OWNED_SETTINGS = %w[DEVELOPMENT_TEAM CODE_SIGN_STYLE].freeze
    BUNDLE_ID_SUFFIX_PATTERN = /\A[A-Za-z0-9.\-]*\z/
    # Platform key => the `-destination` xcodebuild archives for.
    PLATFORMS = { "ios" => "generic/platform=iOS", "macos" => "generic/platform=macOS" }.freeze
    # Settings key => environment variable carrying the credential.
    APPLE_CREDENTIAL_SETTINGS = {
      "asc_api_key_credential" => [ "ASC_KEY_PATH", "file" ],
      "asc_key_id_credential" => [ "ASC_KEY_ID", "env" ],
      "asc_issuer_id_credential" => [ "ASC_ISSUER_ID", "env" ]
    }.freeze

    # Each destination is a class answering the same interface; adding one is
    # a registry entry, not a branch.
    def self.destinations
      { "zealot" => BetaDestination::Zealot, "testflight" => BetaDestination::TestFlight }
    end

    def self.plan(config:, settings: ->(key) { Syrus::Host::PluginSettings.get(SETTINGS_PLUGIN, key) })
      new(config: config, settings: settings).plan
    end

    attr_reader :config

    def initialize(config:, settings:)
      @config = config.to_h.deep_stringify_keys
      @settings = settings
    end

    def plan
      validate!
      Syrus::Host::EcosystemDeployPlan.new(
        commands: commands,
        capabilities: CAPABILITIES,
        timeout_minutes: DEFAULT_TIMEOUT_MINUTES,
        credentials: credentials,
        env: env,
        outputs: destination.outputs,
        label: destination.label
      )
    end

    def platforms
      raw = @config.fetch("platforms", %w[ios])
      raw.is_a?(Array) ? raw.map { |p| p.to_s.strip } : [ raw.to_s.strip ]
    end

    def setting(key) = @settings.call(key).to_s.strip
    def config_string(key) = @config[key].to_s.strip

    def archive_path(platform) = "#{OUTPUT_DIR}/#{archive_name}-#{platform}.xcarchive"

    def auth_flags
      '-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" ' \
        '-authenticationKeyIssuerID "$ASC_ISSUER_ID"'
    end

    # Release archive of one platform with automatic, cloud-managed signing.
    def archive_command(platform)
      settings = [ 'DEVELOPMENT_TEAM="$APPLE_TEAM_ID"', "CODE_SIGN_STYLE=Automatic", *suffix_settings,
        *extra_settings ]
      settings.insert(1, 'CURRENT_PROJECT_VERSION="$BUILD_NUMBER"') if build_number_source == "commit_count"
      <<~SH
        xcodebuild archive #{build_target} -scheme #{scheme.shellescape} -configuration #{configuration.shellescape} \\
          -destination '#{PLATFORMS.fetch(platform)}' -derivedDataPath #{DERIVED_DATA} \\
          -archivePath #{archive_path(platform)} \\
          #{auth_flags} \\
          #{settings.join(" \\\n  ")}
      SH
    end

    private

    def destination_key = @config.fetch("destination", "zealot").to_s.strip

    def destination
      @destination ||= (self.class.destinations[destination_key] ||
        raise(ArgumentError, "destination must be one of #{self.class.destinations.keys.join(', ')}")).new(self)
    end

    def validate!
      destination
      unknown = @config.keys - BASE_KEYS - destination.allowed_keys
      raise ArgumentError, "unknown key(s): #{unknown.sort.join(', ')}" if unknown.any?
      validate_platforms!
      raise ArgumentError, "scheme is required" if scheme.empty?
      raise ArgumentError, "set exactly one of project or workspace" unless [ project, workspace ].count(&:present?) == 1
      unless bundle_id_suffix.match?(BUNDLE_ID_SUFFIX_PATTERN)
        raise ArgumentError, "bundle_id_suffix may only contain letters, digits, '.' and '-'"
      end
      raise ArgumentError, "display_name_suffix must be a single line" if display_name_suffix.match?(/[\r\n]/)
      validate_build_options!
      destination.validate!
    end

    def validate_build_options!
      unless configuration.match?(CONFIGURATION_PATTERN)
        raise ArgumentError, "configuration may only contain letters, digits, '.', '_', '-' and spaces"
      end
      unless BUILD_NUMBER_SOURCES.include?(build_number_source)
        raise ArgumentError, "build_number must be one of #{BUILD_NUMBER_SOURCES.join(', ')}"
      end
      unless expected_bundle_id.empty? || expected_bundle_id.match?(BUNDLE_ID_PATTERN)
        raise ArgumentError, "expected_bundle_id may only contain letters, digits, '.' and '-'"
      end
      validate_build_settings!
      validate_before!
    end

    def validate_build_settings!
      raw = @config["build_settings"]
      raise ArgumentError, "build_settings must be a mapping of NAME to value" unless raw.nil? || raw.is_a?(Hash)

      build_settings.each do |name, value|
        raise ArgumentError, "build_settings name #{name.inspect} is not a valid build setting name" unless name.match?(SETTING_NAME_PATTERN)
        raise ArgumentError, "build_settings #{name} must be a single line" if value.match?(/[\r\n]/)
        next unless reserved_settings.include?(name)

        raise ArgumentError, "build_settings may not set #{name}: the plugin owns it"
      end
    end

    def validate_before!
      raw = @config["before"]
      raise ArgumentError, "before must be a list of commands" unless raw.nil? || raw.is_a?(Array)

      before.each do |cmd|
        raise ArgumentError, "before commands must be non-empty single-line strings" if cmd.empty? || cmd.match?(/[\r\n]/)
      end
    end

    def reserved_settings
      owned = OWNED_SETTINGS.dup
      owned << "CURRENT_PROJECT_VERSION" if build_number_source == "commit_count"
      owned << "BUNDLE_ID_SUFFIX" unless bundle_id_suffix.empty?
      owned << "DISPLAY_NAME_SUFFIX" unless display_name_suffix.strip.empty?
      owned
    end

    def validate_platforms!
      list = platforms
      raise ArgumentError, "platforms must name at least one of #{PLATFORMS.keys.join(', ')}" if list.empty?
      unsupported = list - PLATFORMS.keys
      raise ArgumentError, "unsupported platform(s): #{unsupported.join(', ')} (use #{PLATFORMS.keys.join(', ')})" if unsupported.any?
      raise ArgumentError, "platforms lists a platform twice" if list.uniq.size != list.size
    end

    def scheme = @config["scheme"].to_s.strip
    def project = @config["project"].to_s.strip
    def workspace = @config["workspace"].to_s.strip
    def bundle_id_suffix = @config["bundle_id_suffix"].to_s.strip
    # Not stripped: a leading space is the whole point of `" α"`.
    def display_name_suffix = @config["display_name_suffix"].to_s
    def configuration = @config["configuration"].to_s.strip.then { |c| c.empty? ? "Release" : c }
    def build_number_source = @config["build_number"].to_s.strip.then { |b| b.empty? ? "commit_count" : b }
    def expected_bundle_id = @config["expected_bundle_id"].to_s.strip

    def build_settings
      (@config["build_settings"] || {}).to_h { |name, value| [ name.to_s.strip, value.to_s ] }
    end

    def before = Array(@config["before"]).map { |cmd| cmd.to_s.strip }
    def xcodegen? = project.match?(/\.ya?ml\z/i)

    def env
      { "APPLE_TEAM_ID" => setting("apple_team_id") }.merge(destination.env)
    end

    def credentials
      settings = destination.credential_settings.merge(APPLE_CREDENTIAL_SETTINGS)
      settings.each_with_object({}) do |(key, (variable, delivery)), result|
        handle = setting(key)
        next if handle.empty?

        result[variable] = { "handle" => handle, "delivery" => delivery, "url" => credential_url(variable) }.compact
      end
    end

    def credential_url(variable)
      base = env["ZEALOT_URL"]
      "#{base}/api/apps/upload" if variable == "ZEALOT_TOKEN" && base.present?
    end

    def commands
      [ [ "preflight", preflight ], *xcodegen_command, *before_command, [ "build number", build_number ],
        *bundle_id_command, *destination.deliver_commands ].map do |name, run|
        Syrus::Host::EcosystemDeployCommand.new(name: name, run: run)
      end
    end

    def xcodegen_command
      return [] unless xcodegen?

      [ [ "xcodegen", <<~SH ] ]
        xcodegen generate --spec #{project.shellescape} --project "$(dirname #{project.shellescape})"
        XCODEPROJ_COUNT="$(find "$(dirname #{project.shellescape})" -maxdepth 1 -name '*.xcodeproj' | wc -l | tr -d ' ')"
        [ "$XCODEPROJ_COUNT" = 1 ] || { echo "expected xcodegen to produce exactly one .xcodeproj, found $XCODEPROJ_COUNT" >&2; exit 1; }
      SH
    end

    # Repository checks run in the workspace under the same `set -e` shell, so a
    # non-zero exit stops the deploy before anything is archived or uploaded.
    def before_command
      return [] if before.empty?

      [ [ "before", before.join("\n") + "\n" ] ]
    end

    # Resolves the bundle ID the chosen scheme, configuration and SDK build to,
    # and fails before archiving when it is not the one the store record expects.
    def bundle_id_command
      return [] if expected_bundle_id.empty?

      [ [ "verify bundle ID", <<~SH ] ]
        RESOLVED_BUNDLE_ID="$(xcodebuild -showBuildSettings #{build_target} -scheme #{scheme.shellescape} \\
          -configuration #{configuration.shellescape} -sdk iphoneos #{probe_settings} 2>/dev/null \\
          | sed -n 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = //p' | head -n 1)"
        if [ "$RESOLVED_BUNDLE_ID" != #{expected_bundle_id.shellescape} ]; then
          echo "expected bundle ID #{expected_bundle_id} but #{scheme.shellescape} (#{configuration.shellescape}) resolves to '${RESOLVED_BUNDLE_ID}'" >&2
          exit 1
        fi
      SH
    end

    def preflight
      checks = destination.required_variables.map do |name|
        %(: "${#{name}:?#{name} is not set: #{destination.required_hint}}")
      end
      "#{checks.join("\n")}\nDEPLOY_DEADLINE=$(( $(date +%s) + #{DEFAULT_TIMEOUT_MINUTES * 60} ))\n" \
        "mkdir -p #{OUTPUT_DIR} #{DERIVED_DATA}\n" \
        "rm -rf #{OUTPUT_DIR}/export #{OUTPUT_DIR}/export-* #{OUTPUT_DIR}/*.xcarchive\n"
    end

    # Commit count of the landed sha: monotonic on the default branch, the same
    # scheme as ios/scripts/version.sh. It needs full history. iOS and macOS
    # are separate TestFlight platforms and share the number.
    def build_number
      return project_build_number if build_number_source == "project"

      <<~'SH'
        if [ "$(git rev-parse --is-shallow-repository)" = true ]; then git fetch --unshallow --quiet; fi
        GIT_SHA="$(git rev-parse HEAD)"
        BUILD_NUMBER="$(git rev-list --count "$GIT_SHA")"
        echo "building $GIT_SHA as build $BUILD_NUMBER"
      SH
    end

    # The project file owns the number (`CURRENT_PROJECT_VERSION`); nothing is
    # passed to xcodebuild, so the archive and the upload agree with the repo.
    def project_build_number
      <<~SH
        if [ "$(git rev-parse --is-shallow-repository)" = true ]; then git fetch --unshallow --quiet; fi
        GIT_SHA="$(git rev-parse HEAD)"
        BUILD_NUMBER="$(xcodebuild -showBuildSettings #{build_target} -scheme #{scheme.shellescape} \\
          -configuration #{configuration.shellescape} -sdk iphoneos #{probe_settings} 2>/dev/null \\
          | sed -n 's/^[[:space:]]*CURRENT_PROJECT_VERSION = //p' | head -n 1)"
        [ -n "$BUILD_NUMBER" ] || { echo "could not resolve CURRENT_PROJECT_VERSION from the project" >&2; exit 1; }
        echo "building $GIT_SHA as project build $BUILD_NUMBER"
      SH
    end

    def extra_settings = build_settings.map { |name, value| "#{name}=#{value.shellescape}" }

    def build_target
      return "-workspace #{workspace.shellescape}" if workspace.present?

      xcodegen? ? '-project "$(find "$(dirname ' + project.shellescape + ')" -maxdepth 1 -name \'*.xcodeproj\')"' : "-project #{project.shellescape}"
    end

    # The suffixes reach every target through `$(BUNDLE_ID_SUFFIX)` and
    # `$(DISPLAY_NAME_SUFFIX)` in the app's own settings, so extensions and
    # App Group / keychain-group entitlements follow the app's bundle ID.
    def suffix_settings
      settings = []
      settings << "BUNDLE_ID_SUFFIX=#{bundle_id_suffix.shellescape}" unless bundle_id_suffix.empty?
      settings << "DISPLAY_NAME_SUFFIX=#{display_name_suffix.shellescape}" unless display_name_suffix.strip.empty?
      settings
    end

    # The settings the archive passes that can change what a probe resolves, so
    # `-showBuildSettings` sees the same values the archive will build with.
    def probe_settings = [ *suffix_settings, *extra_settings ].join(" ")

    def archive_name = scheme.gsub(/[^A-Za-z0-9._-]/, "_")
  end
end
