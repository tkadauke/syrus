require "shellwords"

module Ios
  # Expands `deploy: { type: zealot_ios }` into the commands that build an ad-hoc
  # signed .ipa and upload it to a Zealot instance. Expansion is pure data: the
  # commit, branch, CI link and previous upload are only known when the deploy
  # runs, so the commands read them from git and from `SYRUS_DEPLOY_*`
  # environment variables, and every secret arrives as an environment variable
  # or file path the credential store injects. Nothing secret appears in the
  # commands, the plan or `.syrus.yml`.
  class ZealotDeployType
    SETTINGS_PLUGIN = "ios".freeze
    CAPABILITIES = { "os" => "macos" }.freeze
    # A cold Release archive of a mid-sized app plus export and upload.
    DEFAULT_TIMEOUT_MINUTES = 60
    DERIVED_DATA = ".syrus/DerivedData".freeze
    OUTPUT_DIR = "build/syrus".freeze
    RELEASE_URL_FILE = "#{OUTPUT_DIR}/zealot_release_url.txt".freeze
    CHANNEL_KEY_FILE = "#{OUTPUT_DIR}/zealot_channel_key.txt".freeze
    ALLOWED_KEYS = %w[type mode run allow_unapproved min_interval_minutes project workspace scheme
      bundle_id_suffix display_name_suffix channel_key].freeze
    BUNDLE_ID_SUFFIX_PATTERN = /\A[A-Za-z0-9.\-]*\z/
    # Settings key => environment variable carrying the credential.
    CREDENTIAL_SETTINGS = {
      "zealot_token_credential" => [ "ZEALOT_TOKEN", "env" ],
      "asc_api_key_credential" => [ "ASC_KEY_PATH", "file" ],
      "asc_key_id_credential" => [ "ASC_KEY_ID", "env" ],
      "asc_issuer_id_credential" => [ "ASC_ISSUER_ID", "env" ]
    }.freeze

    def self.plan(config:, settings: ->(key) { Syrus::Host::PluginSettings.get(SETTINGS_PLUGIN, key) })
      new(config: config, settings: settings).plan
    end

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
        outputs: { "zealot_release_url" => RELEASE_URL_FILE, "zealot_channel_key" => CHANNEL_KEY_FILE },
        label: "Zealot (iOS ad hoc)"
      )
    end

    private

    def validate!
      unknown = @config.keys - ALLOWED_KEYS
      raise ArgumentError, "unknown key(s): #{unknown.sort.join(', ')}" if unknown.any?
      raise ArgumentError, "scheme is required" if scheme.empty?
      raise ArgumentError, "set exactly one of project or workspace" unless [ project, workspace ].count(&:present?) == 1
      unless bundle_id_suffix.match?(BUNDLE_ID_SUFFIX_PATTERN)
        raise ArgumentError, "bundle_id_suffix may only contain letters, digits, '.' and '-'"
      end
      raise ArgumentError, "display_name_suffix must be a single line" if display_name_suffix.match?(/[\r\n]/)
    end

    def scheme = @config["scheme"].to_s.strip
    def project = @config["project"].to_s.strip
    def workspace = @config["workspace"].to_s.strip
    def bundle_id_suffix = @config["bundle_id_suffix"].to_s.strip
    # Not stripped: a leading space is the whole point of `" α"`.
    def display_name_suffix = @config["display_name_suffix"].to_s
    def channel_key = @config["channel_key"].to_s.strip
    def xcodegen? = project.match?(/\.ya?ml\z/i)
    def setting(key) = @settings.call(key).to_s.strip

    def env
      { "ZEALOT_URL" => setting("zealot_base_url").chomp("/"), "APPLE_TEAM_ID" => setting("apple_team_id"),
        "ZEALOT_CHANNEL_KEY" => channel_key }
    end

    # The Zealot token goes to the upload endpoint and nowhere else; naming it
    # lets a credential restricted to the Zealot host be leased for the deploy.
    def credentials
      CREDENTIAL_SETTINGS.each_with_object({}) do |(key, (variable, delivery)), result|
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
      [ [ "preflight", preflight ], *xcodegen_command, [ "build number", build_number ], [ "archive", archive ],
        [ "export", export_archive ], [ "upload to Zealot", upload ] ].map do |name, run|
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

    def preflight
      required = %w[ZEALOT_URL ZEALOT_TOKEN APPLE_TEAM_ID ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID]
      checks = required.map do |name|
        %(: "${#{name}:?#{name} is not set: configure the iOS plugin's Zealot and App Store Connect settings}")
      end
      "#{checks.join("\n")}\nmkdir -p #{OUTPUT_DIR} #{DERIVED_DATA}\nrm -rf #{OUTPUT_DIR}/export #{OUTPUT_DIR}/*.xcarchive\n"
    end

    # Commit count of the landed sha: monotonic on the default branch, the same
    # scheme as ios/scripts/version.sh. It needs full history.
    def build_number
      <<~'SH'
        if [ "$(git rev-parse --is-shallow-repository)" = true ]; then git fetch --unshallow --quiet; fi
        GIT_SHA="$(git rev-parse HEAD)"
        BUILD_NUMBER="$(git rev-list --count "$GIT_SHA")"
        echo "building $GIT_SHA as build $BUILD_NUMBER"
      SH
    end

    def build_target
      return "-workspace #{workspace.shellescape}" if workspace.present?

      xcodegen? ? '-project "$(find "$(dirname ' + project.shellescape + ')" -maxdepth 1 -name \'*.xcodeproj\')"' : "-project #{project.shellescape}"
    end

    def auth_flags
      '-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" ' \
        '-authenticationKeyIssuerID "$ASC_ISSUER_ID"'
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

    def archive
      build_settings = [ 'DEVELOPMENT_TEAM="$APPLE_TEAM_ID"', 'CURRENT_PROJECT_VERSION="$BUILD_NUMBER"',
        "CODE_SIGN_STYLE=Automatic", *suffix_settings ]
      <<~SH
        xcodebuild archive #{build_target} -scheme #{scheme.shellescape} -configuration Release \\
          -destination 'generic/platform=iOS' -derivedDataPath #{DERIVED_DATA} \\
          -archivePath #{OUTPUT_DIR}/#{archive_name}.xcarchive \\
          #{auth_flags} \\
          #{build_settings.join(" \\\n  ")}
      SH
    end

    def archive_name = scheme.gsub(/[^A-Za-z0-9._-]/, "_")

    # `release-testing` is Xcode's name for ad-hoc distribution. Automatic
    # signing plus the API key makes Xcode use Apple's cloud-managed
    # distribution certificate and refresh the ad-hoc profile, so the worker
    # needs no signing keychain.
    def export_archive
      <<~SH
        cat > #{OUTPUT_DIR}/ExportOptions.plist <<PLIST
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>method</key><string>release-testing</string>
          <key>teamID</key><string>$APPLE_TEAM_ID</string>
          <key>signingStyle</key><string>automatic</string>
          <key>destination</key><string>export</string>
          <key>stripSwiftSymbols</key><true/>
        </dict></plist>
        PLIST
        xcodebuild -exportArchive -archivePath #{OUTPUT_DIR}/#{archive_name}.xcarchive \\
          -exportPath #{OUTPUT_DIR}/export -exportOptionsPlist #{OUTPUT_DIR}/ExportOptions.plist \\
          #{auth_flags}
      SH
    end

    # Secrets reach curl through a config on stdin, so they never appear in
    # argv, and the shell never traces them. Free-text fields come from files
    # (`field=<file`), which curl sends verbatim.
    def upload
      <<~'SH'
        # The channel key is configured, or remembered from the previous
        # successful deploy of this repository (core exposes its outputs), or
        # empty, in which case Zealot creates the app and channel on upload.
        ZEALOT_CHANNEL_KEY="${ZEALOT_CHANNEL_KEY:-${SYRUS_DEPLOY_PREVIOUS_OUTPUT_ZEALOT_CHANNEL_KEY:-}}"
        IPA="$(find build/syrus/export -maxdepth 1 -name '*.ipa' | head -n 1)"
        [ -n "$IPA" ] || { echo "export produced no .ipa" >&2; exit 1; }
        BRANCH="${SYRUS_DEPLOY_BRANCH:-$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')}"
        BRANCH="${BRANCH:-main}"
        if [ -n "${SYRUS_DEPLOY_PREVIOUS_SHA:-}" ] && git cat-file -e "$SYRUS_DEPLOY_PREVIOUS_SHA^{commit}" 2>/dev/null; then
          git log --format='- %s' "$SYRUS_DEPLOY_PREVIOUS_SHA..$GIT_SHA" > build/syrus/changelog.txt
        else
          git log -n 20 --format='- %s' "$GIT_SHA" > build/syrus/changelog.txt
        fi
        esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
        {
          echo "form-string = \"token=$(esc "$ZEALOT_TOKEN")\""
          echo "form = \"file=@$(esc "$IPA")\""
          [ -z "${ZEALOT_CHANNEL_KEY:-}" ] || echo "form-string = \"channel_key=$(esc "$ZEALOT_CHANNEL_KEY")\""
          echo "form-string = \"release_type=adhoc\""
          echo "form-string = \"branch=$(esc "$BRANCH")\""
          echo "form-string = \"git_commit=$GIT_SHA\""
          echo "form-string = \"ci_url=$(esc "${SYRUS_DEPLOY_CI_URL:-}")\""
          echo "form = \"changelog=<build/syrus/changelog.txt\""
        } | curl --silent --show-error --fail-with-body -K - -o build/syrus/zealot-response.json "$ZEALOT_URL/api/apps/upload"
        python3 - <<'PY'
        import json
        body = json.load(open("build/syrus/zealot-response.json"))
        def pick(*names):
            for name in names:
                if body.get(name):
                    return str(body[name])
            return ""
        url = pick("release_url", "url", "install_url")
        if not url:
            raise SystemExit("Zealot response had no release URL (keys: %s)" % ", ".join(sorted(body)))
        open("build/syrus/zealot_release_url.txt", "w").write(url + "\n")
        open("build/syrus/zealot_channel_key.txt", "w").write(pick("channel_key", "channel") + "\n")
        print("[deploy] Zealot release: " + url)
        PY
      SH
    end
  end
end
