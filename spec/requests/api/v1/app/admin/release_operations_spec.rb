require "rails_helper"
require "support/coworker_base_release_helpers"

RSpec.describe "Release actions", type: :request do
  let(:user) { Factories.user(admin: true) }
  let(:path) { "/api/v1/app/admin/release_operations" }
  before { sign_in_as(user) }

  def read(command = nil, query = "")
    post "/api/v1/app/actions/#{command ? "lookup" : "discover"}",
      params: { provider: "core.releases", account: user.id, route: "/", selection: [], command:, query: }, as: :json
    expect(response).to be_successful
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def invoke(operation, **params)
    post "#{path}/#{operation}", params: { account: user.id }.merge(params), as: :json
  end

  it "reports temporary blocks without offering unavailable choices" do
    expect(read).to include(include("key" => "discardChanges", "disabled" => be_present), include("key" => "auditImages", "disabled" => nil))
    expect(read("discardChanges")).to be_empty
  end

  it "rejects non-admin reads and writes" do
    user.update!(global_role: "user")
    expect(read).to be_empty
    invoke("advance")
    expect(response).to have_http_status(:forbidden)
  end

  it "discards only the selected pending revision" do
    change = PluginChange.create!(action: "remove", plugin_name: "weather", staged_by: user, status: "pending")
    target = read("discardChanges", "weath").fetch(0)
    expect(target).to include("id" => change.id.to_s, "type" => "change")
    invoke("discard_changes", target: target.merge("revision" => "old"))
    expect(response).to have_http_status(:conflict)
    expect(change.reload.status).to eq("pending")
    invoke("discard_changes", target:)
    expect(response).to have_http_status(:no_content)
    expect(change.reload.status).to eq("superseded")
    invoke("discard_changes", target:)
    expect(response).to have_http_status(:conflict)
  end

  it "reviews an active drain before clearing and rejects a replay" do
    drain = MacosWorkerDrain.create!(hostname: "mac-a", state: "draining")
    target = read("clearRollout").fetch(0)
    invoke("review", command: "clearRollout", target:)
    expect(response.parsed_body.fetch("label")).to include("mac-a")
    expect(drain.reload).to be_active
    invoke("clear_rollout", target:)
    expect(response).to be_successful
    expect(drain.reload.state).to eq("completed")
    invoke("force_terminate", target:)
    expect(response).to have_http_status(:conflict)
    expect(drain.reload.force_terminate_at).to be_nil
  end

  it "never drains a different worker when an explicit host disappears" do
    InstanceVersion.create!(role: "worker", hostname: "other", capabilities: { os: [ "macos" ] }, version: "old", started_at: Time.current)
    expect { MacosWorkerRollout.drain!(hostname: "missing") }.to raise_error(ArgumentError)
    expect(MacosWorkerDrain.exists?).to be(false)
  end

  it "stages a release and preserves pending work until the operator decides" do
    release = PluginRelease.create!(name: "weather", version: "2", content_digest: "c" * 64,
      source: "upload", trust_label: "unsigned_local", size_bytes: 100)
    target = read("stageRelease", "weather").fetch(0)
    invoke("stage_release", target:)
    expect(response).to have_http_status(:created)
    expect(PluginChange.pending.find_by!(plugin_release: release).action).to eq("install")
    expect(release.plugin_installations).to be_empty
    expect(read("deleteRelease", "weather")).to be_empty
    invoke("stage_release", target:)
    expect(response).to have_http_status(:conflict)
  end

  it "stages removal of the exact installation without removing it" do
    release = PluginRelease.create!(name: "weather", version: "1", content_digest: "a" * 64,
      source: "bundled", trust_label: "official", size_bytes: 0)
    installation = PluginInstallation.create!(plugin_name: release.name, plugin_release: release)
    target = read("stageRemoval", "weather").fetch(0)
    invoke("stage_removal", target:, account: -1)
    expect(response).to have_http_status(:conflict)
    expect(PluginChange.pending.where(plugin_name: release.name)).to be_empty
    invoke("stage_removal", target:)
    expect(response).to have_http_status(:created)
    expect(PluginChange.pending.find_by!(plugin_name: release.name)).to be_remove
    expect(installation.reload.plugin_release).to eq(release)
  end

  it "cancels only live builds with the selected version" do
    namespace = RuntimeImageNamespace.create!(name: "test/images", owner_kind: "test", owner_ref: "1", provider_key: SyntheticRuntimeImageProvider.new.key)
    source = RuntimeImages::Builds::SourceCapture.capture(kind: "git", ref: "git://repo", revision: "d" * 40)
    build = RuntimeImages::Builds::Orchestrator.new.submit(namespace:, source:, recipe: {}, platform: "linux/amd64", requester_kind: "test", requester_ref: "1")
    target = read("cancelBuild", "amd64").fetch(0)
    invoke("cancel_build", target:)
    expect(response).to have_http_status(:accepted)
    expect(build.reload).to be_canceled
    expect(read("cancelBuild")).to be_empty
  end

  it "binds a drain and force request to the reviewed worker and release" do
    AppSetting.current.update!(macos_worker_desired_release: { "git_sha" => "abc1234" })
    InstanceVersion.create!(role: "worker", hostname: "mac-a", capabilities: { os: [ "macos" ] }, version: "old", started_at: Time.current)
    target = read("drain", "mac-a").fetch(0)
    invoke("drain", target:)
    expect(response).to be_successful
    drain = MacosWorkerDrain.find_by!(hostname: "mac-a")
    expect(drain.desired_git_sha).to eq("abc1234")
    invoke("advance", desired: "old")
    expect(response).to have_http_status(:conflict)
    invoke("force_terminate", target: read("forceTerminate").fetch(0))
    expect(response).to be_successful
    expect(drain.reload.force_terminate_at).to be_present
  end

  it "rejects force termination after the reviewed release changes or disappears" do
    settings = AppSetting.current
    settings.update!(macos_worker_desired_release: { "git_sha" => "abc1234" })
    drain = MacosWorkerDrain.create!(hostname: "mac-a", desired_git_sha: "abc1234")
    target = read("forceTerminate").fetch(0)
    invoke("review", command: "forceTerminate", target:)
    expect(response).to be_successful
    sha = SecureRandom.hex(10)
    artifact = MacosWorkerRelease.store!(git_sha: sha, io: StringIO.new("next"), artifact_name: "worker.tar.gz",
      sha256: Digest::SHA256.hexdigest("next"), signature: "signed")
    MacosWorkerRelease.activate!(git_sha: sha, base_url: "https://example.test")
    invoke("force_terminate", target:)
    expect(response).to have_http_status(:conflict)
    expect(drain.reload.force_terminate_at).to be_nil
    expect(read("forceTerminate")).to be_empty

    settings.reload.update!(macos_worker_desired_release: {})
    invoke("force_terminate", target:)
    expect(response).to have_http_status(:conflict)
    expect(drain.reload.force_terminate_at).to be_nil
    expect(read("forceTerminate")).to be_empty
  ensure
    artifact&.purge
  end

  it "preserves the active worker archive when a differently cased duplicate is submitted" do
    sha = "abc" + SecureRandom.hex(10)
    original = MacosWorkerRelease.store!(git_sha: sha, io: StringIO.new("original"), artifact_name: "worker.tar.gz",
      sha256: Digest::SHA256.hexdigest("original"), signature: "signed")
    MacosWorkerRelease.activate!(git_sha: sha, base_url: "https://example.test")
    file = Rack::Test::UploadedFile.new(StringIO.new("replacement"), "application/gzip", true, original_filename: "worker.tar.gz")
    post "#{path}/publish_worker", params: { account: user.id, artifact: file, git_sha: sha.upcase,
      artifact_sha256: Digest::SHA256.hexdigest("replacement"), artifact_signature: "signature" }
    expect(response).to have_http_status(:conflict)
    expect(MacosWorkerRelease.blob_for(sha)).to eq(original)
    expect(original.download).to eq("original")
  ensure
    MacosWorkerRelease.blob_for(sha)&.purge
  end

  describe "protected installer selections" do
    let(:endpoint) { "/api/v1/app/admin/plugin_installer" }

    it "confirms only the reviewed pending change and rejects a replay" do
      change = PluginChange.create!(action: "remove", plugin_name: "weather", staged_by: user, status: "pending")
      other = PluginChange.create!(action: "remove", plugin_name: "notes", staged_by: user, status: "pending")
      selection = { account: user.id, command: "confirmChanges", target: read("confirmChanges", "weather").fetch(0) }
      get endpoint, params: selection
      expect(response.parsed_body.fetch("pending_changes").pluck("id")).to eq([ change.id ])
      post "#{endpoint}/changes/#{other.id}/confirm", params: selection, as: :json
      expect(response).to have_http_status(:conflict)
      expect(other.reload.status).to eq("pending")

      change.touch(time: change.updated_at + 1.second)
      post "#{endpoint}/changes/#{change.id}/confirm", params: selection, as: :json
      expect(response).to have_http_status(:conflict)
      expect(change.reload.status).to eq("pending")
      fresh = selection.merge(target: read("confirmChanges", "weather").fetch(0))
      post "#{endpoint}/changes/#{change.id}/confirm", params: fresh, as: :json
      expect(response).to be_successful
      expect(change.reload).to have_attributes(status: "confirmed", confirmed_by: user)
      get endpoint, params: fresh
      expect(response).to have_http_status(:conflict)
    end

    it "checks the stored release and account on open and its revision again on deletion" do
      release = PluginRelease.create!(name: "weather", version: "2", content_digest: "c" * 64,
        source: "upload", trust_label: "unsigned_local", size_bytes: 100)
      selection = { account: user.id, command: "deleteRelease", target: read("deleteRelease", "weather").fetch(0) }
      get endpoint, params: selection.merge(account: -1)
      expect(response).to have_http_status(:conflict)
      get endpoint, params: selection
      expect(response.parsed_body.fetch("available_releases")).to contain_exactly(include("id" => release.id))
      release.touch(time: release.updated_at + 1.second)
      delete "#{endpoint}/releases/#{release.id}", params: selection, as: :json
      expect(response).to have_http_status(:conflict)
      expect(PluginRelease.exists?(release.id)).to be(true)
      fresh = selection.merge(target: read("deleteRelease", "weather").fetch(0))
      delete "#{endpoint}/releases/#{release.id}", params: fresh, as: :json
      expect(response).to have_http_status(:no_content)
      expect(PluginRelease.exists?(release.id)).to be(false)
      get endpoint, params: fresh
      expect(response).to have_http_status(:conflict)
    end
  end

  it "rejects registry handoffs after removal and re-registration at the same URL" do
    allow(Addrinfo).to receive(:getaddrinfo).and_call_original
    allow(Addrinfo).to receive(:getaddrinfo).with("registry.example.test", any_args).and_return([ Addrinfo.ip("93.184.216.34") ])
    endpoint = "/api/v1/app/admin/plugin_installer/registries"
    registry = PluginRegistry.create!(name: "weather", url: "https://registry.example.test")
    target = read("removeRegistry", "weather").fetch(0)
    handoff = { account: user.id, command: "removeRegistry", target: }
    get endpoint, params: handoff.merge(target: target.except("id"))
    expect(response).to have_http_status(:conflict)
    get endpoint, params: handoff
    expect(response.parsed_body.fetch("registries").pluck("id")).to eq([ registry.id ])
    delete "#{endpoint}/#{registry.id}", params: handoff, as: :json
    expect(response).to have_http_status(:no_content)
    post endpoint, params: { name: "replacement", url: registry.url }, as: :json
    expect(response).to have_http_status(:created)
    get endpoint, params: handoff
    expect(response).to have_http_status(:conflict)
    delete "#{endpoint}/#{registry.id}", params: handoff, as: :json
    expect(response).to have_http_status(:conflict)
    edit = handoff.merge(command: "editRegistry", enabled: false)
    patch "#{endpoint}/#{registry.id}", params: edit, as: :json
    expect(response).to have_http_status(:conflict)
    expect(registry.reload).to have_attributes(enabled: true, removed_at: nil)
    patch "#{endpoint}/#{registry.id}", params: edit.merge(target: read("editRegistry", "replacement").fetch(0)), as: :json
    expect(response).to be_successful
    expect(registry.reload.enabled).to be(false)
  end

  it "publishes a digest-checked artifact separately from activation" do
    sha = SecureRandom.hex(12)
    file = Rack::Test::UploadedFile.new(StringIO.new("artifact"), "application/gzip", true, original_filename: "worker.tar.gz")
    post "#{path}/publish_worker", params: { account: user.id, artifact: file, git_sha: sha,
      artifact_sha256: Digest::SHA256.hexdigest("artifact"), artifact_signature: "signature" }
    expect(response).to have_http_status(:created)
    expect(MacosWorkerRelease.desired_git_sha).not_to eq(sha)
    target = read("activate", sha).fetch(0)
    invoke("activate", target:)
    expect(response).to have_http_status(:no_content)
    expect(MacosWorkerRelease.desired_git_sha).to eq(sha)
  ensure
    MacosWorkerRelease.blob_for(sha)&.purge
  end

  context "with signed base images" do
    include CoworkerBaseReleaseHelpers

    before do
      allow(RuntimeImages::BaseReleases).to receive(:new).and_return(base_releases)
    end

    it "disables promotion when no candidate can launch" do
      candidate.runtime_image.update!(provenance: {})
      expect(read).to include(include("key" => "promote", "disabled" => be_present))
      expect(read("promote")).to be_empty
    end

    it "counts eligible choices toward the picker limit" do
      eligible = candidate
      candidate.runtime_image.update!(provenance: {})
      expect(Actions::Providers::Releases.new.lookup("promote", "", 1)).to contain_exactly(include(id: eligible.id.to_s))
    end

    it "promotes, rolls back, sets support and revokes with an audit actor" do
      previous = active_base
      replacement = candidate
      invoke("promote", target: read("promote").fetch(0))
      expect(response).to be_successful
      expect(replacement.reload.promoted_by).to eq("user:#{user.id}")
      invoke("rollback", target: read("rollback").fetch(0))
      expect(previous.reload).to be_active
      target = read("support").find { |row| row["id"] == replacement.id.to_s }
      invoke("support", target:, supported_until: 7.days.from_now.iso8601)
      expect(replacement.reload.supported_until).to be_present
      invoke("revoke", target:, reason: "withdraw", severity: "standard")
      expect(response).to have_http_status(:conflict)
      fresh = read("revoke").find { |row| row["id"] == replacement.id.to_s }
      invoke("revoke", target: fresh, reason: "withdraw", severity: "standard")
      expect(replacement.reload).to be_revoked
      expect(read("support").pluck("id")).not_to include(replacement.id.to_s)
    end
  end

  it "removes a disabled plugin from configuration and rejects its earlier handoff" do
    Syrus::PluginRegistry.register(name: "configurable_fixture", version: "1.0", default_enabled: true,
      disableable: true, experimental: false, requires_syrus: nil, config_schema: [ { key: "city", type: :string, label: "City" } ])
    target = read("configure", "configurable_fixture").fetch(0)
    get "/api/v1/app/admin/plugins/configurable_fixture"
    expect(response.parsed_body.dig("plugin", "action_target")).to eq(target.except("label"))
    invoke("review", command: "configure", target:)
    expect(response.parsed_body.fetch("name")).to eq("configurable_fixture")
    PluginRecord.find_by!(name: "configurable_fixture").update!(enabled: false)
    expect(read("configure", "configurable_fixture")).to be_empty
    patch "/api/v1/app/admin/plugins/configurable_fixture/config", params: { config: { city: "Bonn" }, action_target: target }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(PluginRecord.find_by!(name: "configurable_fixture").config.dig("settings", "city")).to be_nil
    invoke("review", command: "configure", target:)
    expect(response).to have_http_status(:conflict)
  ensure
    Syrus::PluginRegistry.reset!
  end

  it "does not offer deletion of the canonical registry or changes to environment registries" do
    allow(Addrinfo).to receive(:getaddrinfo).and_call_original
    allow(Addrinfo).to receive(:getaddrinfo).with(/github.com|registry.example.test/, any_args).and_return([ Addrinfo.ip("93.184.216.34") ])
    canonical = PluginRegistry.ensure_canonical!
    PluginRegistry.ensure_environment!("https://registry.example.test")
    expect(read("editRegistry")).to include(include("id" => canonical.id.to_s))
    expect(read("editRegistry", "environment")).to be_empty
    expect(read("removeRegistry", canonical.name)).to be_empty
    invoke("review", command: "removeRegistry", target: read("editRegistry", canonical.name).first)
    expect(response).to have_http_status(:conflict)
  end

  it "refuses to restart the fleet for an outdated reviewed plugin revision" do
    state = PluginDesiredState.current
    post "/api/v1/app/admin/plugin_installer/apply", params: { revision: state.revision + 1 }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(state.reload.apply_requested_at).to be_nil
  end

  it "offers only locally clearable quarantines and withdraws the target in safe mode" do
    Dir.mktmpdir do |root|
      env = { "SYRUS_DATA_ROOT" => root }
      safety = Syrus::PluginBootSafety.default(env:)
      allow(Syrus::PluginBootSafety).to receive(:default).and_return(safety)
      safety.quarantine!("weather")
      target = read("clearQuarantine", "weather").fetch(0)
      expect(target["id"]).to eq("weather")
      env["SYRUS_SAFE_MODE"] = "all"
      expect(read("clearQuarantine")).to be_empty
      invoke("review", command: "clearQuarantine", target:)
      expect(response).to have_http_status(:conflict)
      expect(safety.local_quarantines).to have_key("weather")
    end
  end
end
