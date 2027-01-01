require "base64"

class PluginDesiredState::Publisher
  SCHEMA_VERSION = 1
  MANIFEST_KEY = "plugins/desired/manifest.json".freeze
  SIGNATURE_KEY = "plugins/desired/manifest.json.sig".freeze

  def self.publish!(service: ActiveStorage::Blob.service, if_needed: false)
    new(service:).publish!(if_needed:)
  end

  def self.publish_after_commit
    publish!
  rescue StandardError => error
    Rails.logger.error("Plugin change saved but manifest publication failed (#{error.class}). Retrying in the background.")
    enqueue_retry
    yield error if block_given?
  end

  def self.enqueue_retry
    return if PublishPluginDesiredStateJob.perform_later

    Rails.logger.error("Plugin manifest retry declined. Run bin/rails plugin_desired_state:publish.")
  rescue StandardError => error
    Rails.logger.error("Plugin manifest retry failed to enqueue (#{error.class}). Run bin/rails plugin_desired_state:publish.")
  end
  private_class_method :enqueue_retry

  def initialize(service:)
    @service = service
  end

  def publish!(if_needed: false)
    PluginDesiredState.transaction(requires_new: true) do
      state = PluginDesiredState.current
      state.lock!
      payload = manifest_for(state.revision)
      key = PluginDesiredState::SigningKey.current
      if if_needed && state.revision.positive?
        current = JSON.generate(payload)
        next current if published?(current, key)
      end

      state.increment!(:revision)
      manifest = JSON.generate(payload.merge(revision: state.revision))
      signature = Base64.strict_encode64(key.sign(manifest))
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

    body = @service.download(MANIFEST_KEY).b
    return "unpublished" unless JSON.parse(body.dup.force_encoding(Encoding::UTF_8), symbolize_names: true) == expected

    # A failed second upload can leave the previous body with a newer signature.
    PluginDesiredState::SigningKey.valid_signature?(body, @service.download(SIGNATURE_KEY)) ? "published" : "unpublished"
  rescue ActiveStorage::FileNotFoundError, JSON::ParserError
    "unpublished"
  rescue StandardError => error
    Rails.error.report(error, handled: true)
    "unknown"
  end

  private

  def published?(manifest, key)
    @service.download(MANIFEST_KEY).b == manifest.b &&
      @service.download(SIGNATURE_KEY) == Base64.strict_encode64(key.sign(manifest))
  rescue ActiveStorage::FileNotFoundError
    false
  end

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
    if defined?(ActiveStorage::Service::DiskService) && @service.is_a?(ActiveStorage::Service::DiskService)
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
