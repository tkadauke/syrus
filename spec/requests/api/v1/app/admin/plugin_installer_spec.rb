require "rails_helper"
require "ed25519"
require "rubygems/package"
require "zlib"

RSpec.describe "API: plugin installer", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:release) do
    PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: "a" * 64,
      source: "bundled", trust_label: "official", size_bytes: 0, uploaded_by: admin)
  end

  around do |example|
    Dir.mktmpdir do |root|
      @registry_root = root
      example.run
    end
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("SYRUS_DATA_ROOT").and_return(@registry_root)
    allow(ENV).to receive(:[]).with("SYRUS_PLUGIN_REGISTRY_URL").and_return(nil)
    allow(Addrinfo).to receive(:getaddrinfo).and_call_original
    allow(Addrinfo).to receive(:getaddrinfo).with(/(?:\.example\.test|\Agithub\.com)\z/, any_args)
      .and_return([ Addrinfo.ip("93.184.216.34") ])
  end

  it "requires an administrator" do
    get "/api/v1/app/admin/plugin_installer"
    expect(response).to have_http_status(:unauthorized)

    sign_in_as(Factories.user(admin: false))
    get "/api/v1/app/admin/plugin_installer"
    expect(response).to have_http_status(:forbidden)

    [
      [ "/api/v1/app/admin/plugin_installer/apply", {} ],
      [ "/api/v1/app/admin/plugin_installer/publish", {} ],
      [ "/api/v1/app/admin/plugin_installer/stage", { archive: "invalid" } ],
      [ "/api/v1/app/admin/plugin_installer/stage_remove", { name: "weather" } ],
      [ "/api/v1/app/admin/plugin_installer/stage_release", { name: "weather", version: "1.0.0" } ],
      [ "/api/v1/app/admin/plugin_installer/changes/1/confirm", {} ],
      [ "/api/v1/app/admin/plugin_installer/lockfile", { lockfile: "invalid" } ]
    ].each do |path, params|
      post path, params: params
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "protects discards and release deletion from non-admin users" do
    sign_in_as(Factories.user(admin: false))
    %w[changes releases].each do |resource|
      delete "/api/v1/app/admin/plugin_installer/#{resource}/1"
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "manages configured registries but only disables the canonical and keeps environment sources read-only" do
    sign_in_as(admin)
    post "/api/v1/app/admin/plugin_installer/registries", params: { name: "partners", url: "https://partners.example.test" }
    expect(response).to have_http_status(:created)
    registry = PluginRegistry.find_by!(name: "partners")

    refresh_marker = WorkflowWorkspace.data_root.join("plugin-registries", registry.cache_key, "refreshed-at")
    FileUtils.mkdir_p(refresh_marker.dirname)
    FileUtils.touch(refresh_marker)
    get "/api/v1/app/admin/plugin_installer/registries"
    serialized = JSON.parse(response.body).fetch("registries").find { |entry| entry["id"] == registry.id }
    expect(serialized.fetch("last_refresh_at")).to be_present
    expect(serialized).to include("entry_count" => 0, "stale" => false)
    expect(serialized).to have_key("error")

    patch "/api/v1/app/admin/plugin_installer/registries/#{registry.id}", params: { enabled: false }
    expect(response).to have_http_status(:ok)
    expect(registry.reload).not_to be_enabled

    registry_release = PluginRelease.create!(name: "partners_weather", version: "1.0.0", content_digest: "b" * 64,
      source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: registry)
    delete "/api/v1/app/admin/plugin_installer/registries/#{registry.id}"
    expect(response).to have_http_status(:no_content)
    expect(registry.reload.removed_at).to be_present
    expect(registry_release.reload.plugin_registry).to eq(registry)

    stub_const("PluginRegistry::MAX_CONFIGURED", 1)
    PluginRegistry.create!(name: "replacement", url: "https://replacement.example.test")
    post "/api/v1/app/admin/plugin_installer/registries", params: { name: "partners", url: registry.url }
    expect(response).to have_http_status(:unprocessable_content)

    canonical = PluginRegistry.ensure_canonical!
    delete "/api/v1/app/admin/plugin_installer/registries/#{canonical.id}"
    expect(response).to have_http_status(:unprocessable_content)

    allow(ENV).to receive(:[]).with("SYRUS_PLUGIN_REGISTRY_URL").and_return("https://legacy.example.test")
    get "/api/v1/app/admin/plugin_installer/registries"
    environment = PluginRegistry.find_by!(url: "https://legacy.example.test")
    expect(JSON.parse(response.body).fetch("registries")).to include(include("id" => environment.id, "read_only" => true))

    patch "/api/v1/app/admin/plugin_installer/registries/#{environment.id}", params: { enabled: false }
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "batches release counts as the registry list grows" do
    sign_in_as(admin)
    first_registry = PluginRegistry.create!(name: "partners", url: "https://partners.example.test")
    counts_for_registries = lambda do
      metrics = capture_performance_budget { get "/api/v1/app/admin/plugin_installer/registries" }
      expect(response).to have_http_status(:ok)
      metrics.fetch(:queries).grep(/COUNT.*plugin_releases/i).size
    end
    PluginRelease.create!(name: "partners_weather", version: "1.0.0", content_digest: "b" * 64,
      source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: first_registry)
    baseline = counts_for_registries.call
    second_registry = PluginRegistry.create!(name: "community", url: "https://community.example.test")
    PluginRelease.create!(name: "community_weather", version: "1.0.0", content_digest: "c" * 64,
      source: "registry", trust_label: "community", size_bytes: 1, plugin_registry: second_registry)

    expect(counts_for_registries.call).to be <= baseline
    counts = JSON.parse(response.body).fetch("registries").to_h { |registry| [ registry["name"], registry["entry_count"] ] }
    expect(counts).to include("partners" => 1, "community" => 1)
  end

  it "stages a stored release for rollback" do
    sign_in_as(admin)
    PluginChange.create!(plugin_name: "weather", action: "install", plugin_release: release,
      capability_manifest: { "routes" => [ "/weather" ] }, status: "confirmed", staged_by: admin,
      confirmed_by: admin, confirmed_at: Time.current)

    post "/api/v1/app/admin/plugin_installer/stage_release", params: { name: "weather", version: "1.0.0" }

    expect(response).to have_http_status(:created)
    expect(JSON.parse(response.body)).to include("name" => "weather", "version" => "1.0.0",
      "capability_manifest" => { "routes" => [ "/weather" ] })
  end

  def weather_archive
    gemspec = <<~RUBY
      Gem::Specification.new do |spec|
        spec.name = "partners_weather"
        spec.version = "2.0.0"
        spec.metadata["requires_syrus"] = ">= 0"
      end
    RUBY
    path = "plugin/partners_weather.gemspec"
    files = { path => gemspec }
    files["package.json"] = JSON.generate(format_version: 1, name: "partners_weather", version: "2.0.0",
      requires_syrus: ">= 0", files: [ { path:, sha256: Digest::SHA256.hexdigest(gemspec) } ])
    files["CHECKSUMS.sha256"] = files.map { |name, data| "#{Digest::SHA256.hexdigest(data)}  #{name}\n" }.join
    io = StringIO.new
    Zlib::GzipWriter.wrap(io) do |gzip|
      Gem::Package::TarWriter.new(gzip) do |tar|
        files.each { |name, data| tar.add_file_simple(name, 0o644, data.bytesize) { |file| file.write(data) } }
      end
    end
    io.string
  end

  def stub_weather_registry(url)
    archive = weather_archive
    digest = Digest::SHA256.hexdigest(archive)
    key = Ed25519::SigningKey.generate
    public_key = key.verify_key.to_bytes
    fingerprint = Digest::SHA256.hexdigest(public_key)
    entry = "partners_weather/2.0.0.json"
    stub_request(:get, "#{url}/index.json").to_return_json(body: { format_version: 1, trust_store: "trust.json", releases: [ entry ] })
    stub_request(:get, "#{url}/trust.json").to_return_json(body: {
      publishers: [ { fingerprint:, label: "verified", prefix: "partners" } ]
    })
    stub_request(:get, "#{url}/#{entry}").to_return_json(body: {
      name: "partners_weather", version: "2.0.0", description: "Weather", category: "Tools", author: "Partners",
      homepage: url, license: "MIT", requires_syrus: ">= 0", package_url: "#{url}/archive", package_digest: digest,
      signature_url: "#{url}/signature", publisher_key_fingerprint: fingerprint, trust_label_inputs: {}, capability_summary: {}
    })
    stub_request(:get, "#{url}/archive").to_return(body: archive)
    stub_request(:get, "#{url}/signature").to_return_json(body: {
      algorithm: "ed25519", digest:, public_key: Base64.strict_encode64(public_key), fingerprint:,
      signature: Base64.strict_encode64(key.sign(digest))
    })
  end

  it "fetches and stages a registry release by name and version" do
    sign_in_as(admin)
    PluginRegistry.ensure_canonical!.update!(enabled: false)
    registry = PluginRegistry.create!(name: "partners", url: "https://partners.example.test", enabled: true)
    stub_weather_registry(registry.url)

    post "/api/v1/app/admin/plugin_installer/stage_release", params: { name: "partners_weather", version: "2.0.0" }

    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("name" => "partners_weather", "version" => "2.0.0", "source" => "registry")
    staged = PluginRelease.find_by!(name: "partners_weather", version: "2.0.0")
    expect(staged).to have_attributes(trust_label: "verified", source: "registry", plugin_registry: registry)
    expect(staged.archive).to be_attached
  end

  it "renders plugin_release_ambiguous with the candidate registries" do
    sign_in_as(admin)
    %w[partners community].each_with_index do |name, index|
      registry = PluginRegistry.create!(name: name, url: "https://#{name}.example.test")
      PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: index.to_s * 64,
        source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: registry)
    end

    post "/api/v1/app/admin/plugin_installer/stage_release", params: { name: "weather" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(JSON.parse(response.body).fetch("error")).to include(
      "code" => "plugin_release_ambiguous", "registries" => [ "community", "partners" ]
    )
  end

  it "keeps other installer errors under invalid_plugin_package even when they mention ambiguity" do
    sign_in_as(admin)
    allow_any_instance_of(PluginInstaller).to receive(:stage_release!)
      .and_raise(PluginInstaller::Error, "plugin release is ambiguous")

    post "/api/v1/app/admin/plugin_installer/stage_release", params: { name: "weather" }

    expect(JSON.parse(response.body).dig("error", "code")).to eq("invalid_plugin_package")
  end

  let(:stored_release) do
    PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: "a" * 64,
      source: "upload", trust_label: "unsigned_local", size_bytes: 1, uploaded_by: admin)
  end

  def revoking(release)
    Syrus::PluginPackage::TrustStore.new("revoked_releases" => [
      { "name" => release.name, "version" => release.version, "digest" => release.content_digest }
    ])
  end

  it "rejects a revoked release when confirmation would change desired state" do
    sign_in_as(admin)
    change = PluginChange.create!(plugin_name: "weather", action: "install", plugin_release: release,
      capability_manifest: {}, status: "pending", staged_by: admin)
    allow(Syrus::PluginPackage::TrustStore).to receive(:cached).and_return(revoking(release))

    post "/api/v1/app/admin/plugin_installer/changes/#{change.id}/confirm"

    expect(response).to have_http_status(:unprocessable_content)
    expect(PluginInstallation).not_to exist(plugin_name: "weather")
  end

  it "does not offer revoked stored releases for restoration" do
    sign_in_as(admin)
    stored_release
    get "/api/v1/app/admin/plugin_installer"
    expect(response.parsed_body.fetch("available_releases").pluck("id")).to include(stored_release.id)

    allow(Syrus::PluginPackage::TrustStore).to receive(:cached).and_return(revoking(stored_release))
    get "/api/v1/app/admin/plugin_installer"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("available_releases").pluck("id")).not_to include(stored_release.id)
  end

  it "uses each stored release's registry trust store when offering restoration" do
    sign_in_as(admin)
    registry = PluginRegistry.create!(name: "partners", url: "https://partners.example.test")
    registry_release = PluginRelease.create!(name: "partners_weather", version: "1.0.0", content_digest: "b" * 64,
      source: "registry", trust_label: "verified", size_bytes: 1, plugin_registry: registry)
    stored_release
    allow(Syrus::PluginPackage::TrustStore).to receive(:cached).and_return(Syrus::PluginPackage::TrustStore.new({}))
    get "/api/v1/app/admin/plugin_installer"
    expect(response.parsed_body.fetch("available_releases").pluck("id")).to include(registry_release.id)

    allow(Syrus::PluginPackage::TrustStore).to receive(:cached).with(hash_including(plugin_registry: registry))
      .and_return(revoking(registry_release))

    get "/api/v1/app/admin/plugin_installer"

    offered_ids = JSON.parse(response.body).fetch("available_releases").map { |entry| [ entry["name"], entry["version"] ] }
    expect(offered_ids).not_to include([ registry_release.name, registry_release.version ])
    expect(offered_ids).to include([ stored_release.name, stored_release.version ])
  end

  it "does not change desired state until the staged install is confirmed" do
    sign_in_as(admin)
    change = PluginChange.create!(plugin_name: "weather", action: "install", plugin_release: release,
      capability_manifest: { "routes" => [ "/weather" ] }, status: "pending", staged_by: admin)

    get "/api/v1/app/admin/plugin_installer"
    expect(JSON.parse(response.body).fetch("pending_changes").sole.dig("capability_diff", "routes", "added")).to eq([ "/weather" ])
    expect(PluginInstallation).not_to exist(plugin_name: "weather")

    post "/api/v1/app/admin/plugin_installer/changes/#{change.id}/confirm"
    expect(response).to have_http_status(:ok)
    expect(PluginInstallation.find_by!(plugin_name: "weather").plugin_release).to eq(release)
    expect(JSON.parse(response.body)).to include("restart_required" => true)
  end

  it "confirms a saved installation and queues publication when storage is unavailable" do
    sign_in_as(admin)
    external = PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: Digest::SHA256.hexdigest("archive"),
      source: "upload", trust_label: "unsigned_local", size_bytes: 7)
    PluginArtifacts.store!(external, StringIO.new("archive"))
    change = PluginInstaller.new(actor: admin).stage_release!("weather")

    Dir.mktmpdir do |root|
      disk = ActiveStorage::Service::DiskService.new(root:)
      allow(ActiveStorage::Blob).to receive(:service).and_return(disk)
      allow(disk).to receive(:upload).and_raise(IOError)
      expect {
        post "/api/v1/app/admin/plugin_installer/changes/#{change.id}/confirm"
      }.to have_enqueued_job(PublishPluginDesiredStateJob)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("restart_required" => false, "error" => include("code" => "plugin_change_saved"))
      expect(change.reload.status).to eq("confirmed")
      expect(PluginDesiredState.current.revision).to eq(0)

      allow(disk).to receive(:upload).and_call_original
      PublishPluginDesiredStateJob.perform_now
      manifest = JSON.parse(disk.download(PluginDesiredState::Publisher::MANIFEST_KEY))
      expect(manifest.fetch("plugins").sole.fetch("digest")).to eq(external.content_digest)
      expect(PluginDesiredState.current.revision).to eq(1)
    end
  end

  it "stages and confirms removal instead of deleting immediately" do
    PluginInstallation.create!(plugin_name: "weather", plugin_release: release)
    sign_in_as(admin)

    post "/api/v1/app/admin/plugin_installer/stage_remove", params: { name: "weather" }
    change_id = JSON.parse(response.body).fetch("id")
    expect(PluginInstallation).to exist(plugin_name: "weather")

    post "/api/v1/app/admin/plugin_installer/changes/#{change_id}/confirm"
    expect(PluginInstallation).not_to exist(plugin_name: "weather")
  end

  it "replaces an installed release only after an update is confirmed" do
    PluginInstallation.create!(plugin_name: "weather", plugin_release: release)
    replacement = PluginRelease.create!(name: "weather", version: "2.0.0", content_digest: "b" * 64,
      source: "bundled", trust_label: "official", size_bytes: 0, uploaded_by: admin)
    change = PluginChange.create!(plugin_name: "weather", action: "update", plugin_release: replacement,
      capability_manifest: {}, status: "pending", staged_by: admin)
    sign_in_as(admin)

    expect(PluginInstallation.find_by!(plugin_name: "weather").plugin_release).to eq(release)
    post "/api/v1/app/admin/plugin_installer/changes/#{change.id}/confirm"

    expect(response).to have_http_status(:ok)
    expect(PluginInstallation.find_by!(plugin_name: "weather").plugin_release).to eq(replacement)
  end

  it "rejects an invalid package without recording a release" do
    sign_in_as(admin)
    file = Rack::Test::UploadedFile.new(StringIO.new("not an archive"), "application/octet-stream", original_filename: "bad.tar.gz")
    post "/api/v1/app/admin/plugin_installer/stage", params: { archive: file }

    expect(response).to have_http_status(:unprocessable_content)
    expect(PluginRelease.count).to eq(0)
  end

  describe "saved releases and publication" do
    let(:path) { "/api/v1/app/admin/plugin_installer" }
    let(:upload) do
      PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: "b" * 64,
        source: "upload", trust_label: "unsigned_local", size_bytes: 1, uploaded_by: admin).tap do |item|
        item.archive.attach(io: StringIO.new("x"), filename: "weather.archive")
      end
    end

    before { sign_in_as(admin) }

    it "discards only the review, retains its access manifest and deletes only unused releases" do
      change = PluginChange.create!(plugin_name: "weather", action: "install", plugin_release: upload,
        capability_manifest: { "routes" => [ "/weather" ] }, status: "pending", staged_by: admin)
      delete "#{path}/releases/#{upload.id}"
      expect(response).to have_http_status(:conflict)
      delete "#{path}/changes/#{change.id}"
      expect(response).to have_http_status(:no_content)
      get path
      expect(response.parsed_body.fetch("pending_changes")).to be_empty
      expect(response.parsed_body.fetch("available_releases").sole.fetch("id")).to eq(upload.id)

      post "#{path}/stage_release", params: { release_id: upload.id }
      expect(response.parsed_body.dig("capability_diff", "routes", "added")).to eq([ "/weather" ])
      delete "#{path}/changes/#{response.parsed_body.fetch('id')}"
      delete "#{path}/releases/#{upload.id}"
      expect(response).to have_http_status(:no_content)
      expect(PluginRelease.exists?(upload.id)).to be(false)
    end

    it "reports a committed change after publication fails and only applies a current manifest" do
      change = PluginChange.create!(plugin_name: "weather", action: "install", plugin_release: upload,
        capability_manifest: {}, status: "pending", staged_by: admin)
      allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(IOError, "storage offline")
      post "#{path}/changes/#{change.id}/confirm"
      expect(response.parsed_body.fetch("error")).to include("code" => "plugin_change_saved", "message" => "storage offline")
      expect(change.reload.status).to eq("confirmed")
      get path
      expect(response.parsed_body).to include("pending_changes" => [], "publication" => "unpublished", "apply_required" => false)
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("unpublished")
      post "#{path}/apply"
      expect(response).to have_http_status(:conflict)
      allow(ActiveStorage::Blob.service).to receive(:upload).and_call_original
      post "#{path}/publish"
      expect(response).to have_http_status(:no_content)
      get path
      expect(response.parsed_body).to include("publication" => "published", "apply_required" => true)
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("pending_restart")
      delete "#{path}/releases/#{upload.id}"
      expect(response).to have_http_status(:conflict)
      post "#{path}/apply"
      expect(response).to have_http_status(:accepted)
      expect(AdminAction.find_by!(action: "restart", user: admin).params).to include(
        "component" => "all", "force" => true, "source" => "plugin_apply"
      )
      get path
      expect(response.parsed_body.fetch("apply_required")).to be(false)
      PluginDesiredState.current.increment!(:revision)
      get path
      expect(response.parsed_body.fetch("publication")).to eq("unpublished")
    end

    it "detects an unpublished removal even when the revision has not advanced" do
      installation = PluginInstallation.create!(plugin_name: "weather", plugin_release: upload)
      revision = PluginDesiredState.current.revision
      allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(IOError, "storage offline")
      post "#{path}/stage_remove", params: { name: installation.plugin_name }
      post "#{path}/changes/#{response.parsed_body.fetch('id')}/confirm"
      expect(response.parsed_body.dig("error", "code")).to eq("plugin_change_saved")
      expect(PluginDesiredState.current.revision).to eq(revision)
      get path
      expect(response.parsed_body).to include("publication" => "unpublished", "installations" => [], "pending_changes" => [])
      delete "#{path}/releases/#{upload.id}"
      expect(response).to have_http_status(:conflict)
    end

    it "blocks apply until the signature matches the exact published bytes" do
      PluginInstallation.create!(plugin_name: "weather", plugin_release: upload)
      storage = ActiveStorage::Blob.service
      signature_key = PluginDesiredState::Publisher::SIGNATURE_KEY
      body = storage.download(PluginDesiredState::Publisher::MANIFEST_KEY)
      mismatched = Base64.strict_encode64(PluginDesiredState::SigningKey.current.sign("#{body} "))
      allow(storage).to receive(:download).and_call_original
      allow(storage).to receive(:download).with(signature_key).and_return(mismatched)

      get path
      expect(response.parsed_body).to include("publication" => "unpublished", "apply_required" => false)
      post "#{path}/apply"
      expect(response).to have_http_status(:conflict)

      allow(storage).to receive(:download).with(signature_key).and_raise(ActiveStorage::FileNotFoundError)
      get path
      expect(response.parsed_body).to include("publication" => "unpublished", "apply_required" => false)
      post "#{path}/apply"
      expect(response).to have_http_status(:conflict)
    end

    it "keeps Apply available after restart dispatch fails" do
      PluginInstallation.create!(plugin_name: "weather", plugin_release: upload)
      allow(Rails.cache).to receive(:write).and_call_original
      allow(Rails.cache).to receive(:write).with(/\Asyrus:restart_/, any_args).and_raise(IOError, "restart unavailable")

      post "#{path}/apply"
      expect(response.parsed_body.fetch("error")).to include("code" => "plugin_apply_failed", "message" => "restart unavailable")
      get path
      expect(response.parsed_body).to include("publication" => "published", "apply_required" => true)
    end

    it "checks the loaded version, load failures, dependencies and errors before reporting health" do
      PluginInstallation.create!(plugin_name: "weather", plugin_release: release)
      record = PluginRecord.create!(name: "weather", config: {})
      manifest = Syrus::Plugin::Manifest.new(name: "weather", version: "0.9.0", provides: {}, metadata: {},
        default_enabled: true, disableable: true, experimental: false, requires_syrus: nil)
      allow(Syrus::PluginRegistry).to receive(:all_plugins) { [ manifest ] }
      allow(Syrus::PluginRegistry).to receive(:health) { Syrus::PluginHealth.new([ manifest ], enabled_names: %w[weather]) }
      get path
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("pending_restart")
      manifest = manifest.with(version: release.version, loaded: false)
      get path
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("degraded")
      manifest = manifest.with(loaded: true, depends_on: [ "missing" ])
      get path
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("degraded")
      manifest = manifest.with(depends_on: [])
      get path
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("healthy")
      record.update!(last_error_at: Time.current)
      get path
      expect(response.parsed_body.fetch("installations").sole.fetch("health")).to eq("degraded")
    end
  end
end
