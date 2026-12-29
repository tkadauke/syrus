require "base64"

class PluginDesiredState::Publisher
  SCHEMA_VERSION = 1
  MANIFEST_KEY = "plugins/desired/manifest.json".freeze
  SIGNATURE_KEY = "plugins/desired/manifest.json.sig".freeze

  def self.publish!(service: ActiveStorage::Blob.service)
    new(service:).publish!
  end

  def initialize(service:)
    @service = service
  end

  def publish!
    PluginDesiredState.transaction do
      state = PluginDesiredState.current
      state.lock!
      state.increment!(:revision)
      manifest = JSON.generate(manifest_for(state.revision))
      signature = Base64.strict_encode64(PluginDesiredState::SigningKey.current.sign(manifest))
      upload(SIGNATURE_KEY, signature, "application/octet-stream")
      upload(MANIFEST_KEY, manifest, "application/json")
      manifest
    end
  end

  # A failed upload can roll back the revision increment after the installation
  # committed. Compare the contents too, including an empty set after removal.
  def publication_status(revision)
    expected = manifest_for(revision)
    return "published" if revision.zero? && expected[:plugins].empty?

    body = @service.download(MANIFEST_KEY)
    return "unpublished" unless JSON.parse(body, symbolize_names: true) == expected

    # A failed second upload can leave the previous body with a newer signature.
    PluginDesiredState::SigningKey.valid_signature?(body, @service.download(SIGNATURE_KEY)) ? "published" : "unpublished"
  rescue ActiveStorage::FileNotFoundError, JSON::ParserError
    "unpublished"
  rescue StandardError => error
    Rails.error.report(error, handled: true)
    "unknown"
  end

  private

  def manifest_for(revision)
    {
      schema_version: SCHEMA_VERSION,
      revision:,
      plugins: PluginInstallation.includes(:plugin_release).sync_managed.order(:plugin_name).map do |installation|
        release = installation.plugin_release
        {
          name: installation.plugin_name,
          version: release.version,
          digest: release.content_digest,
          size: release.size_bytes,
          roles: installation.roles,
          fleet_quarantined: installation.fleet_quarantined
        }
      end
    }
  end

  def upload(key, content, content_type)
    if @service.is_a?(ActiveStorage::Service::DiskService)
      temporary_key = "#{key}.tmp-#{SecureRandom.hex(8)}"
      @service.upload(temporary_key, StringIO.new(content), checksum: nil, content_type:)
      FileUtils.mkdir_p(File.dirname(@service.send(:path_for, key)))
      File.rename(@service.send(:path_for, temporary_key), @service.send(:path_for, key))
    else
      # S3-compatible PUT replaces an object atomically.
      @service.upload(key, StringIO.new(content), checksum: nil, content_type:)
    end
  end
end
