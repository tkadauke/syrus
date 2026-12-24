require "rails_helper"
require "tmpdir"

RSpec.describe Ios::ZealotDeployType do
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

  it "expands to the ordered stages of an ad-hoc archive and upload" do
    expect(plan.commands.map(&:name)).to eq([ "preflight", "xcodegen", "build number", "archive", "export", "upload to Zealot" ])
  end

  it "runs on macOS with a timeout that fits a cold Release archive" do
    expect(plan.capabilities).to eq("os" => "macos")
    expect(plan.timeout_minutes).to eq(60)
  end

  it "keeps DerivedData and outputs under the workspace" do
    archive = command(plan, "archive")
    expect(archive).to include("-derivedDataPath .syrus/DerivedData", "-archivePath build/syrus/SoundFinder.xcarchive")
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
      expect(script).not_to include("zealot-token", "asc-p8")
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

  describe "validation" do
    it "requires a scheme" do
      expect { plan("scheme" => "") }.to raise_error(ArgumentError, /scheme is required/)
    end

    it "requires exactly one of project and workspace" do
      expect { plan("project" => nil) }.to raise_error(ArgumentError, /exactly one/)
      expect { plan("workspace" => "A.xcworkspace") }.to raise_error(ArgumentError, /exactly one/)
    end

    it "rejects a bundle_id_suffix that could inject shell or break the bundle ID" do
      expect { plan("bundle_id_suffix" => ".a; rm -rf /") }.to raise_error(ArgumentError, /bundle_id_suffix/)
    end

    it "rejects unknown keys" do
      expect { plan("shceme" => "x") }.to raise_error(ArgumentError, /unknown key.*shceme/)
    end

    it "rejects a multi-line display name suffix" do
      expect { plan("display_name_suffix" => "a\nb") }.to raise_error(ArgumentError, /single line/)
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
