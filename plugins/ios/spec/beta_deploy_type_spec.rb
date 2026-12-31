require "rails_helper"
require "tmpdir"
require "open3"

RSpec.describe Ios::BetaDeployType do
  let(:stored) do
    { "zealot_base_url" => "https://apps.example.com/", "zealot_token_credential" => "zealot-token",
      "asc_api_key_credential" => "asc-p8", "asc_key_id_credential" => "asc-key-id",
      "asc_issuer_id_credential" => "asc-issuer", "apple_team_id" => "TEAM123456" }
  end
  let(:settings) { ->(key) { stored[key] } }
  let(:config) do
    { "type" => "zealot_ios", "mode" => "continuous", "project" => "App/project.yml", "scheme" => "SoundFinder",
      "bundle_id_suffix" => ".alpha", "display_name_suffix" => " α" }
  end

  def plan(overrides = {}, with_settings = settings)
    described_class.plan(config: config.merge(overrides), settings: with_settings)
  end

  def command(plan, name) = plan.commands.find { |c| c.name == name }.run

  def expect_stages(plan, stages)
    names = plan.commands.map(&:name)
    expect(names.select { |name| stages.include?(name) }).to eq(stages)
  end

  it "expands to the ordered stages of an ad-hoc archive and upload" do
    expect_stages(plan, [ "preflight", "xcodegen", "build number", "archive", "export", "upload to Zealot" ])
  end

  it "runs on macOS with a timeout that fits a cold Release archive" do
    expect(plan.capabilities).to eq("os" => "macos")
    expect(plan.timeout_minutes).to eq(60)
  end

  it "keeps DerivedData and outputs under the workspace" do
    archive = command(plan, "archive")
    expect(archive).to include("-derivedDataPath .syrus/DerivedData", "-archivePath build/syrus/SoundFinder-ios.xcarchive")
    expect(plan.outputs.values).to all(start_with("build/syrus/"))
  end

  describe "xcodegen" do
    it "generates the project from a spec and builds the generated project" do
      expect(command(plan, "xcodegen")).to include("xcodegen generate --spec App/project.yml")
      expect(command(plan, "archive")).to include("-project \"$(find \"$(dirname App/project.yml)\"")
    end

    it "skips xcodegen for an .xcodeproj and uses it directly" do
      plan = plan("project" => "App/App.xcodeproj")
      expect(plan.commands.map(&:name)).not_to include("xcodegen")
      expect(command(plan, "archive")).to include("-project App/App.xcodeproj")
    end

    it "builds a workspace when given one" do
      plan = plan("project" => nil, "workspace" => "App.xcworkspace")
      expect(command(plan, "archive")).to include("-workspace App.xcworkspace")
    end
  end

  describe "archive" do
    subject(:archive) { command(plan, "archive") }

    it "archives Release for generic iOS with the team, build number and automatic signing" do
      expect(archive).to include("-configuration Release", "-destination 'generic/platform=iOS'",
        'DEVELOPMENT_TEAM="$APPLE_TEAM_ID"', 'CURRENT_PROJECT_VERSION="$BUILD_NUMBER"', "CODE_SIGN_STYLE=Automatic")
    end

    it "authenticates provisioning updates with the App Store Connect API key" do
      expect(archive).to include("-allowProvisioningUpdates", '-authenticationKeyPath "$ASC_KEY_PATH"',
        '-authenticationKeyID "$ASC_KEY_ID"', '-authenticationKeyIssuerID "$ASC_ISSUER_ID"')
    end

    it "passes the suffixes as build settings and shell-quotes them" do
      expect(archive).to include("BUNDLE_ID_SUFFIX=.alpha", "DISPLAY_NAME_SUFFIX=\\ \\α")
    end

    it "omits suffix settings when none are configured" do
      archive = command(plan("bundle_id_suffix" => nil, "display_name_suffix" => nil), "archive")
      expect(archive).not_to include("BUNDLE_ID_SUFFIX", "DISPLAY_NAME_SUFFIX")
    end

    it "derives the build number from the commit count of the landed sha" do
      expect(command(plan, "build number")).to include('BUILD_NUMBER="$(git rev-list --count "$GIT_SHA")"')
    end
  end

  describe "export" do
    it "exports ad hoc with automatic signing and the API key" do
      export = command(plan, "export")
      expect(export).to include("<string>release-testing</string>", "<key>signingStyle</key><string>automatic</string>",
        "-exportArchive", "-allowProvisioningUpdates")
    end
  end

  describe "upload" do
    subject(:upload) { command(plan, "upload to Zealot") }

    it "posts the ipa with release metadata to the Zealot upload API" do
      expect(upload).to include('"$ZEALOT_URL/api/apps/upload"', "release_type=adhoc", "branch=", "git_commit=$GIT_SHA",
        "ci_url=", "changelog=<build/syrus/changelog.txt", "channel_key=")
    end

    it "remembers the channel key from the previous successful deploy when none is configured" do
      expect(upload).to include("ZEALOT_CHANNEL_KEY=\"${ZEALOT_CHANNEL_KEY:-${SYRUS_DEPLOY_PREVIOUS_OUTPUT_ZEALOT_CHANNEL_KEY:-}}\"")
      expect(plan.outputs).to include("zealot_channel_key" => "build/syrus/zealot_channel_key.txt")
    end

    it "keeps the token out of argv by sending it through a curl config on stdin" do
      expect(upload).to include("curl --silent --show-error --fail-with-body -K -")
      expect(upload).not_to match(/curl[^\n]*token/)
    end
  end

  describe "settings and credentials" do
    it "injects credentials by credential-store handle, never by value" do
      expect(plan.credentials).to eq(
        "ZEALOT_TOKEN" => { "handle" => "zealot-token", "delivery" => "env", "url" => "https://apps.example.com/api/apps/upload" },
        "ASC_KEY_PATH" => { "handle" => "asc-p8", "delivery" => "file" },
        "ASC_KEY_ID" => { "handle" => "asc-key-id", "delivery" => "env" },
        "ASC_ISSUER_ID" => { "handle" => "asc-issuer", "delivery" => "env" }
      )
    end

    it "passes the base URL (without trailing slash) and team ID as plain environment" do
      expect(plan.env).to include("ZEALOT_URL" => "https://apps.example.com", "APPLE_TEAM_ID" => "TEAM123456")
    end

    it "does not put any stored credential handle into the commands" do
      script = plan.script
      plan.credentials.each_value { |credential| expect(script).not_to include(credential.fetch("handle")) }
    end

    it "expands even when unconfigured, and the deploy then fails fast naming the missing variable" do
      unconfigured = plan({}, ->(_) { nil })
      expect(unconfigured.credentials).to be_empty
      expect(command(unconfigured, "preflight")).to include('${ZEALOT_TOKEN:?', '${APPLE_TEAM_ID:?')
    end

    it "passes a configured channel key through" do
      expect(plan("channel_key" => "abc123").env).to include("ZEALOT_CHANNEL_KEY" => "abc123")
    end
  end

  describe "build options" do
    it "archives the configured configuration and scheme" do
      archive = command(plan("scheme" => "SoundFinderDev", "configuration" => "Beta"), "archive")
      expect(archive).to include("-scheme SoundFinderDev", "-configuration Beta")
    end

    it "defaults the configuration to Release" do
      expect(command(plan, "archive")).to include("-configuration Release")
    end

    it "passes extra build settings, shell-quoted so $(inherited) reaches xcodebuild literally" do
      archive = command(plan("build_settings" => { "SWIFT_ACTIVE_COMPILATION_CONDITIONS" => "$(inherited) TESTFLIGHT_BETA" }), "archive")
      expect(archive).to include('SWIFT_ACTIVE_COMPILATION_CONDITIONS=\\$\\(inherited\\)\\ TESTFLIGHT_BETA')
    end

    it "reads the build number from the project and passes nothing when build_number is project" do
      plan = plan("build_number" => "project")
      expect(command(plan, "build number")).to include("-showBuildSettings", "CURRENT_PROJECT_VERSION = ")
      expect(command(plan, "archive")).not_to include("CURRENT_PROJECT_VERSION")
    end

    it "lets build_settings set CURRENT_PROJECT_VERSION only when the project owns the number" do
      plan = plan("build_number" => "project", "build_settings" => { "CURRENT_PROJECT_VERSION" => "9" })
      expect(command(plan, "archive")).to include("CURRENT_PROJECT_VERSION=9")
    end

    it "runs before commands after project generation and before the build number and archive" do
      plan = plan("before" => [ "Scripts/check-pack-pins.sh", "Scripts/other.sh" ])
      expect_stages(plan, [ "preflight", "xcodegen", "before", "build number", "archive", "export", "upload to Zealot" ])
      expect(command(plan, "before")).to eq("Scripts/check-pack-pins.sh\nScripts/other.sh\n")
      expect(plan.script).to start_with("set -euo pipefail")
    end

    it "fails a before command's non-zero exit before anything else runs" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "deploy.sh"), "set -euo pipefail\n#{command(plan("before" => [ "false" ]), "before")}\necho reached\n")
        out = IO.popen([ "bash", File.join(dir, "deploy.sh") ], err: [ :child, :out ], &:read)
        expect(out).not_to include("reached")
      end
    end

    it "verifies the resolved bundle ID before archiving" do
      plan = plan("expected_bundle_id" => "com.example.designwall", "configuration" => "Release")
      expect_stages(plan, [ "preflight", "xcodegen", "build number", "verify bundle ID", "archive", "export", "upload to Zealot" ])
      check = command(plan, "verify bundle ID")
      expect(check).to include("-showBuildSettings", "-scheme SoundFinder", "-configuration Release", "-sdk iphoneos",
        "PRODUCT_BUNDLE_IDENTIFIER", "!= com.example.designwall", "exit 1")
    end

    it "resolves the bundle ID and project build number with the archive's suffix and build settings" do
      plan = plan("build_number" => "project", "bundle_id_suffix" => ".dev", "expected_bundle_id" => "com.example.designwall.dev",
        "build_settings" => { "FOO" => "bar" })
      [ "verify bundle ID", "build number" ].each do |name|
        expect(command(plan, name)).to include("-sdk iphoneos", "BUNDLE_ID_SUFFIX=.dev", "FOO=bar")
      end
    end

    it "does not verify the bundle ID unless asked" do
      expect(plan.commands.map(&:name)).not_to include("verify bundle ID")
    end

    it "rejects invalid option values" do
      expect { plan("build_number" => "random") }.to raise_error(ArgumentError)
      expect { plan("configuration" => "Rel; ls") }.to raise_error(ArgumentError)
      expect { plan("expected_bundle_id" => "a b") }.to raise_error(ArgumentError)
      expect { plan("build_settings" => "X=1") }.to raise_error(ArgumentError)
      expect { plan("build_settings" => { "A B" => "1" }) }.to raise_error(ArgumentError)
      expect { plan("build_settings" => { "A" => "1\n2" }) }.to raise_error(ArgumentError)
      expect { plan("before" => "x.sh") }.to raise_error(ArgumentError)
      expect { plan("before" => [ "" ]) }.to raise_error(ArgumentError)
    end

    it "treats a build_settings collision with a plugin-owned setting as a parse error" do
      %w[DEVELOPMENT_TEAM CODE_SIGN_STYLE CURRENT_PROJECT_VERSION BUNDLE_ID_SUFFIX].each do |name|
        expect { plan("build_settings" => { name => "x" }) }.to raise_error(ArgumentError)
      end
    end
  end

  describe "validation" do
    it "requires a scheme" do
      expect { plan("scheme" => "") }.to raise_error(ArgumentError)
    end

    it "requires exactly one of project and workspace" do
      expect { plan("project" => nil) }.to raise_error(ArgumentError)
      expect { plan("workspace" => "A.xcworkspace") }.to raise_error(ArgumentError)
    end

    it "rejects a bundle_id_suffix that could inject shell or break the bundle ID" do
      expect { plan("bundle_id_suffix" => ".a; rm -rf /") }.to raise_error(ArgumentError)
    end

    it "rejects unknown keys" do
      expect { plan("shceme" => "x") }.to raise_error(ArgumentError)
    end

    it "rejects a multi-line display name suffix" do
      expect { plan("display_name_suffix" => "a\nb") }.to raise_error(ArgumentError)
    end
  end

  describe "destination: testflight" do
    let(:config) do
      { "type" => "ios_beta", "destination" => "testflight", "platforms" => %w[ios macos], "project" => "App/project.yml",
        "scheme" => "DesignWall", "testflight_groups" => [ "Internal", "QA" ] }
    end
    let(:tf) { plan }

    it "archives, checks and uploads each platform, then finalizes each" do
      expect_stages(tf, [
        "preflight", "xcodegen", "build number", "write App Store Connect helper",
        "archive ios", "check App Store Connect app ios", "upload ios to TestFlight",
        "archive macos", "check App Store Connect app macos", "upload macos to TestFlight",
        "finalize ios on TestFlight", "finalize macos on TestFlight"
      ])
    end

    it "archives generic iOS and macOS destinations with a shared build number" do
      expect(command(tf, "archive ios")).to include("-destination 'generic/platform=iOS'", 'CURRENT_PROJECT_VERSION="$BUILD_NUMBER"')
      expect(command(tf, "archive macos")).to include("-destination 'generic/platform=macOS'", 'CURRENT_PROJECT_VERSION="$BUILD_NUMBER"')
      expect(command(tf, "archive macos")).to include("-archivePath build/syrus/DesignWall-macos.xcarchive")
    end

    it "exports app-store-connect with destination upload and no version management" do
      upload = command(tf, "upload macos to TestFlight")
      expect(upload).to include("<string>app-store-connect</string>", "<key>destination</key><string>upload</string>",
        "<key>manageAppVersionAndBuildNumber</key><false/>", "<key>uploadSymbols</key><true/>",
        "-exportArchive", '-authenticationKeyPath "$ASC_KEY_PATH"', "ExportOptions-macos.plist")
    end

    it "needs no Zealot setting and names only the App Store Connect credentials" do
      expect(tf.credentials.keys).to contain_exactly("ASC_KEY_PATH", "ASC_KEY_ID", "ASC_ISSUER_ID")
      expect(tf.env.keys).not_to include(a_string_starting_with("ZEALOT"))
      expect(tf.env.keys).to include("APPLE_TEAM_ID", "TESTFLIGHT_GROUPS", "TESTFLIGHT_MAX_WAIT_MINUTES", "TESTFLIGHT_WAIT_MARGIN_MINUTES")
      expect(command(tf, "preflight")).not_to include("ZEALOT")
      expect(tf.env["TESTFLIGHT_GROUPS"]).to eq('["Internal","QA"]')
    end

    it "collects one TestFlight URL per platform" do
      expect(tf.outputs).to eq("testflight_url_ios" => "build/syrus/testflight_url_ios.txt",
        "testflight_url_macos" => "build/syrus/testflight_url_macos.txt")
      expect(plan("platforms" => %w[macos]).outputs.keys).to eq([ "testflight_url_macos" ])
    end

    # Run the emitted CLI with fake App Store responses and a fixed signature
    # from the openssl boundary. No network or signing key is needed.
    def run_helper(mode, apps: [], builds: [], groups: [])
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "build/syrus"))
        script = command(tf, "write App Store Connect helper")
        system("bash", "-c", script, chdir: dir, exception: true)
        env = tf.env.merge("BUNDLE_ID" => "org.example.app", "BUILD_NUMBER" => "42", "DEPLOY_DEADLINE" => "0",
          "ASC_KEY_ID" => "key", "ASC_ISSUER_ID" => "issuer", "ASC_KEY_PATH" => "unused",
          "RESPONSES" => { apps: apps, builds: builds, betaGroups: groups }.to_json)
        output, status = Open3.capture2e(env, "python3", "-I", "-c", <<~PYTHON, mode, "ios", chdir: dir)
          import io, json, os, runpy, sys, urllib.parse
          from unittest.mock import patch

          def respond(request, **kwargs):
              path = urllib.parse.urlparse(request.full_url).path
              with open("requests.jsonl", "a") as log:
                  print(json.dumps([path, request.get_header("Authorization")]), file=log)
              data = json.loads(os.environ["RESPONSES"])[path.split("/")[-1]]
              return io.BytesIO(json.dumps({"data": data}).encode())

          with patch("urllib.request.urlopen", respond), patch("subprocess.run") as sign, patch("time.sleep", side_effect=AssertionError):
              sign.return_value.stdout = bytes([0x30, 6, 2, 1, 1, 2, 1, 2])
              runpy.run_path("build/syrus/testflight.py", run_name="__main__")
        PYTHON
        url = File.join(dir, tf.outputs.fetch("testflight_url_ios"))
        requests = File.readlines(File.join(dir, "requests.jsonl")).map { |line| JSON.parse(line) }
        [ output, status, File.exist?(url) ? File.read(url).strip : nil, requests ]
      end
    end

    let(:app) { { id: "123", attributes: { bundleId: "org.example.app" } } }

    it "fails before uploading when the app record is missing, naming the bundle ID" do
      output, status = run_helper("check")
      expect(status).not_to be_success
      expect(output).to include("org.example.app")
      expect(command(tf, "check App Store Connect app ios")).to include("python3 build/syrus/testflight.py check ios", "BUNDLE_ID=")
    end

    it "reports 'still processing' instead of failing when processing outlives the deadline" do
      output, status, url = run_helper("finalize", apps: [ app ], builds: [ { attributes: { processingState: "PROCESSING" } } ])
      expect(status).to be_success, output
      expect(output).to include("PROCESSING")
      expect(url).to eq("https://appstoreconnect.apple.com/apps/123/testflight/ios")
    end

    it "defaults platforms to iOS" do
      config.delete("platforms")
      expect(plan.commands.map(&:name)).to include("archive ios")
      expect(plan.commands.map(&:name)).not_to include("archive macos")
    end

    it "rejects groups that are not a list of names" do
      expect { plan("testflight_groups" => "Internal") }.to raise_error(ArgumentError)
    end

    it "rejects Zealot-only keys" do
      expect { plan("channel_key" => "x") }.to raise_error(ArgumentError)
    end

    it "emits valid bash and valid Python" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "deploy.sh")
        File.write(path, tf.script)
        expect(system("bash", "-n", path)).to be(true)
        helper = File.join(dir, "helper.py")
        File.write(helper, Ios::BetaDestination::TestFlight::HELPER_SOURCE)
        expect(system("python3", "-I", "-m", "py_compile", helper)).to be(true)
      end
    end

    it "signs the JWT's ECDSA signature as raw r||s" do
      groups = %w[Internal QA].map { |name| { id: name, attributes: { name: name, isInternalGroup: true } } }
      output, status, _, requests = run_helper("check", apps: [ app ], groups: groups)
      expect(status).to be_success, output
      expect(requests.map(&:first)).to include("/v1/apps/123/betaGroups")
      requests.each do |_, authorization|
        signature = authorization.split(".").last
        expect(Base64.urlsafe_decode64(signature).unpack1("H*")).to eq(("00" * 31 + "01") + ("00" * 31 + "02"))
      end
    end
  end

  describe "destination: zealot" do
    it "explains the lack of ad-hoc macOS distribution to Zealot users" do
      expect { plan("platforms" => %w[ios macos]) }.to raise_error(ArgumentError) { |error| expect(error.message).to include("macos", "Zealot", "ad-hoc") }
    end

    it "rejects unknown destinations and platforms" do
      expect { plan("destination" => "appstore") }.to raise_error(ArgumentError)
      expect { plan("platforms" => %w[tvos]) }.to raise_error(ArgumentError)
      expect { plan("platforms" => []) }.to raise_error(ArgumentError)
    end

    it "treats the zealot_ios alias like ios_beta with destination zealot" do
      expect(plan("type" => "ios_beta", "destination" => "zealot").commands.map(&:name)).to eq(plan.commands.map(&:name))
    end
  end

  describe "the generated script" do
    it "is valid bash" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "deploy.sh")
        File.write(path, plan.script)
        expect(system("bash", "-n", path)).to be(true)
      end
    end
  end
end
