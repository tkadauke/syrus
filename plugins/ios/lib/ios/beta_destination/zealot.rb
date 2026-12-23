module Ios
  module BetaDestination
    # Ships one ad-hoc signed iOS `.ipa` to a self-hosted Zealot. Mac builds
    # cannot be distributed ad hoc, so only iOS is supported.
    class Zealot
      RELEASE_URL_FILE = "#{BetaDeployType::OUTPUT_DIR}/zealot_release_url.txt".freeze
      CHANNEL_KEY_FILE = "#{BetaDeployType::OUTPUT_DIR}/zealot_channel_key.txt".freeze

      def initialize(type)
        @type = type
      end

      def allowed_keys = %w[channel_key]
      def label = "Zealot (iOS ad hoc)"
      def required_variables = %w[ZEALOT_URL ZEALOT_TOKEN APPLE_TEAM_ID ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID]
      def required_hint = "configure the iOS plugin's Zealot and App Store Connect settings"
      def credential_settings = { "zealot_token_credential" => [ "ZEALOT_TOKEN", "env" ] }
      def outputs = { "zealot_release_url" => RELEASE_URL_FILE, "zealot_channel_key" => CHANNEL_KEY_FILE }

      def validate!
        return if @type.platforms == %w[ios]

        raise ArgumentError, "platforms: #{@type.platforms.join(', ')} cannot ship to Zealot: Mac builds have no ad-hoc " \
          "distribution, so use destination: testflight for macos"
      end

      def env
        { "ZEALOT_URL" => @type.setting("zealot_base_url").chomp("/"), "ZEALOT_CHANNEL_KEY" => @type.config_string("channel_key") }
      end

      def deliver_commands
        [ [ "archive", @type.archive_command("ios") ], [ "export", export_archive ], [ "upload to Zealot", upload ] ]
      end

      private

      def archive_path = @type.archive_path("ios")

      # `release-testing` is Xcode's name for ad-hoc distribution. Automatic
      # signing plus the API key makes Xcode use Apple's cloud-managed
      # distribution certificate and refresh the ad-hoc profile, so the worker
      # needs no signing keychain.
      def export_archive
        <<~SH
          cat > #{BetaDeployType::OUTPUT_DIR}/ExportOptions.plist <<PLIST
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
          xcodebuild -exportArchive -archivePath #{archive_path} \\
            -exportPath #{BetaDeployType::OUTPUT_DIR}/export -exportOptionsPlist #{BetaDeployType::OUTPUT_DIR}/ExportOptions.plist \\
            #{@type.auth_flags}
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
end
