module Ios
  module BetaDestination
    # Uploads each platform's archive to TestFlight through `xcodebuild
    # -exportArchive` (`destination: upload`), then, bounded by the deploy
    # deadline, waits for Apple's processing and adds the build to the
    # configured internal groups through the App Store Connect API.
    class TestFlight
      # Time the deploy keeps back from its timeout so a slow processing wait
      # ends as "uploaded, still processing" instead of a killed step.
      WAIT_MARGIN_MINUTES = 5
      MAX_WAIT_MINUTES = 30
      HELPER = "#{BetaDeployType::OUTPUT_DIR}/testflight.py".freeze

      # Talks to the App Store Connect API with the plugin's key handles. The
      # JWT is signed with `openssl`, so the worker needs no Python packages.
      HELPER_SOURCE = <<~'PYTHON'.freeze
        import base64, json, os, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

        API = "https://api.appstoreconnect.apple.com"
        PLATFORMS = {"ios": "IOS", "macos": "MAC_OS"}


        def b64(raw):
            return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


        def der_to_raw(der):
            # ECDSA signatures come out of openssl as DER; JWT wants r || s.
            i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
            parts = []
            while i < len(der):
                size = der[i + 1]
                parts.append(int.from_bytes(der[i + 2:i + 2 + size], "big").to_bytes(32, "big"))
                i += 2 + size
            return b"".join(parts)


        def token():
            now = int(time.time())
            head = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
            body = b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200,
                                   "aud": "appstoreconnect-v1"}).encode())
            signed = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
                                    input=(head + "." + body).encode(), capture_output=True, check=True).stdout
            return head + "." + body + "." + b64(der_to_raw(signed))


        def call(method, path, params=None, payload=None):
            url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
            request = urllib.request.Request(url, method=method, headers={
                "Authorization": "Bearer " + token(), "Content-Type": "application/json"})
            data = json.dumps(payload).encode() if payload is not None else None
            with urllib.request.urlopen(request, data=data, timeout=60) as response:
                text = response.read().decode()
            return json.loads(text) if text else {}


        def find_app(bundle_id):
            found = call("GET", "/v1/apps", {"filter[bundleId]": bundle_id, "limit": "10"})["data"]
            found = [app for app in found if app["attributes"]["bundleId"] == bundle_id]
            if not found:
                raise SystemExit("App Store Connect has no app record for bundle ID %s. Create the app in App Store "
                                 "Connect first: the API cannot create one." % bundle_id)
            return found[0]["id"]


        def internal_groups(app_id):
            wanted = json.loads(os.environ.get("TESTFLIGHT_GROUPS") or "[]")
            if not wanted:
                return []
            groups = call("GET", "/v1/apps/%s/betaGroups" % app_id, {"limit": "200"})["data"]
            by_name = {g["attributes"]["name"]: g for g in groups if g["attributes"].get("isInternalGroup")}
            missing = [name for name in wanted if name not in by_name]
            if missing:
                raise SystemExit("TestFlight has no internal group named: %s" % ", ".join(missing))
            return [by_name[name]["id"] for name in wanted]


        def page(app_id, platform, build_id=None):
            url = "https://appstoreconnect.apple.com/apps/%s/testflight/%s" % (app_id, platform)
            return url + ("/" + build_id if build_id else "")


        def finalize(platform, bundle_id):
            app_id = find_app(bundle_id)
            out = "build/syrus/testflight_url_%s.txt" % platform
            open(out, "w").write(page(app_id, platform) + "\n")
            wait = float(os.environ.get("TESTFLIGHT_MAX_WAIT_MINUTES", "30")) * 60
            margin = float(os.environ.get("TESTFLIGHT_WAIT_MARGIN_MINUTES", "5")) * 60
            deadline = min(time.time() + wait, float(os.environ.get("DEPLOY_DEADLINE", "inf")) - margin)
            while True:
                builds = call("GET", "/v1/builds", {
                    "filter[app]": app_id, "filter[version]": os.environ["BUILD_NUMBER"],
                    "filter[preReleaseVersion.platform]": PLATFORMS[platform],
                    "sort": "-uploadedDate", "limit": "1"})["data"]
                state = builds[0]["attributes"]["processingState"] if builds else "NOT_VISIBLE_YET"
                if state == "VALID":
                    break
                if state in ("FAILED", "INVALID"):
                    raise SystemExit("TestFlight processing of the %s build %s" % (platform, state.lower()))
                if time.time() >= deadline:
                    print("[deploy] %s build %s uploaded, still processing (%s); not waiting any longer. %s"
                          % (platform, os.environ["BUILD_NUMBER"], state, page(app_id, platform)))
                    return
                time.sleep(30)
            build_id = builds[0]["id"]
            for group_id in internal_groups(app_id):
                try:
                    call("POST", "/v1/betaGroups/%s/relationships/builds" % group_id,
                         payload={"data": [{"type": "builds", "id": build_id}]})
                except urllib.error.HTTPError as error:
                    if error.code != 409:
                        raise SystemExit("adding the build to a TestFlight group failed: %s %s"
                                         % (error.code, error.read().decode()[:500]))
            open(out, "w").write(page(app_id, platform, build_id) + "\n")
            print("[deploy] %s build %s is on TestFlight: %s" % (platform, os.environ["BUILD_NUMBER"], page(app_id, platform, build_id)))


        mode, platform = sys.argv[1], sys.argv[2]
        bundle_id = os.environ["BUNDLE_ID"]
        try:
            if mode == "check":
                internal_groups(find_app(bundle_id))
                print("[deploy] App Store Connect has an app record for %s" % bundle_id)
            else:
                finalize(platform, bundle_id)
        except urllib.error.HTTPError as error:
            raise SystemExit("App Store Connect API error: %s %s" % (error.code, error.read().decode()[:500]))
      PYTHON

      def initialize(type)
        @type = type
      end

      def allowed_keys = %w[testflight_groups]
      def label = "TestFlight"
      def required_variables = %w[APPLE_TEAM_ID ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID]
      def required_hint = "configure the iOS plugin's App Store Connect settings"
      def credential_settings = {}
      def outputs = @type.platforms.to_h { |key| [ "testflight_url_#{key}", url_file(key) ] }

      def validate!
        groups = @type.config["testflight_groups"]
        return if groups.nil? || (groups.is_a?(Array) && groups.all? { |g| g.is_a?(String) && !g.strip.empty? })

        raise ArgumentError, "testflight_groups must be a list of internal group names"
      end

      def env
        { "TESTFLIGHT_GROUPS" => JSON.generate(Array(@type.config["testflight_groups"]).map(&:strip)),
          "TESTFLIGHT_MAX_WAIT_MINUTES" => MAX_WAIT_MINUTES.to_s,
          "TESTFLIGHT_WAIT_MARGIN_MINUTES" => WAIT_MARGIN_MINUTES.to_s }
      end

      def deliver_commands
        uploads = [ [ "write App Store Connect helper", write_helper ] ] + @type.platforms.flat_map do |key|
          [ [ "archive #{key}", @type.archive_command(key) ],
            [ "check App Store Connect app #{key}", helper("check", key) ],
            [ "upload #{key} to TestFlight", export_and_upload(key) ] ]
        end
        uploads + @type.platforms.map { |key| [ "finalize #{key} on TestFlight", helper("finalize", key) ] }
      end

      private

      def write_helper
        "cat > #{HELPER} <<'PY'\n#{HELPER_SOURCE}PY\n"
      end

      def url_file(key) = "#{BetaDeployType::OUTPUT_DIR}/testflight_url_#{key}.txt"

      # Reads the bundle ID and build number back from the archive, so the
      # bundle ID suffix and the build number are whatever was really built.
      def archive_facts(key)
        <<~SH
          ARCHIVE_PATH=#{@type.archive_path(key)}
          BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleIdentifier' "$ARCHIVE_PATH/Info.plist")"
          export BUNDLE_ID
        SH
      end

      def helper(mode, key)
        "#{archive_facts(key)}export BUILD_NUMBER DEPLOY_DEADLINE\npython3 #{HELPER} #{mode} #{key}\n"
      end

      def export_and_upload(key)
        <<~SH
          #{archive_facts(key).chomp}
          EXPORT_DIR=#{BetaDeployType::OUTPUT_DIR}/export-#{key}
          cat > #{BetaDeployType::OUTPUT_DIR}/ExportOptions-#{key}.plist <<PLIST
          <?xml version="1.0" encoding="UTF-8"?>
          <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
          <plist version="1.0"><dict>
            <key>method</key><string>app-store-connect</string>
            <key>destination</key><string>upload</string>
            <key>teamID</key><string>$APPLE_TEAM_ID</string>
            <key>signingStyle</key><string>automatic</string>
            <key>manageAppVersionAndBuildNumber</key><false/>
            <key>uploadSymbols</key><true/>
          </dict></plist>
          PLIST
          xcodebuild -exportArchive -archivePath "$ARCHIVE_PATH" \\
            -exportPath "$EXPORT_DIR" -exportOptionsPlist #{BetaDeployType::OUTPUT_DIR}/ExportOptions-#{key}.plist \\
            #{@type.auth_flags}
        SH
      end
    end
  end
end
