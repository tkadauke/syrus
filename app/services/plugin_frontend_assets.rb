require "digest"

class PluginFrontendAssets
  Asset = Data.define(:plugin_name, :kind, :path, :content_type, :hash)

  CONTENT_TYPES = {
    bundle: "text/javascript; charset=utf-8",
    css: "text/css; charset=utf-8",
    locale: "application/json; charset=utf-8"
  }.freeze

  def self.entries
    enabled_manifests.filter_map do |manifest|
      bundle = asset_for(manifest, :bundle)
      next unless bundle

      css = asset_for(manifest, :css)
      hash = Digest::SHA256.hexdigest([ bundle, css ].compact.map { |asset| File.binread(asset.path) }.join)
      {
        name: manifest.name,
        bundle_url: url_for(manifest.name, :bundle, hash),
        css_url: (url_for(manifest.name, :css, hash) if css),
        locales: locale_assets(manifest).map do |asset|
          locale, namespace = asset.kind.to_s.split(":", 2)
          { locale: locale, namespace: namespace, url: locale_url_for(manifest.name, locale, namespace, asset.hash) }
        end,
        hash: hash
      }.compact
    end
  end

  def self.find_locale(plugin_name, locale, namespace)
    return unless %w[en de la].include?(locale.to_s) && namespace.to_s.match?(/\A[a-zA-Z0-9_-]+\z/)

    manifest = enabled_manifests.find { |candidate| candidate.name == plugin_name }
    return unless manifest

    locale_assets(manifest).find { |asset| asset.kind == "#{locale}:#{namespace}" }
  end

  # Core management pages can display installed plugin metadata even when
  # the plugin is disabled. Only read declared, root-confined locale assets.
  def self.localized_string(manifest, locale, namespace, key)
    each_locale_path(manifest) do |kind, path|
      next unless kind == "#{locale}:#{namespace}"

      value = JSON.parse(path.read)
      key.split(".").each do |part|
        return unless value.is_a?(Hash)
        value = value[part]
      end
      return value.presence if value.is_a?(String)
    end
    nil
  rescue JSON::ParserError
    nil
  end

  def self.find(plugin_name, kind)
    kind = kind.to_s.to_sym
    return unless CONTENT_TYPES.key?(kind)

    manifest = enabled_manifests.find { |candidate| candidate.name == plugin_name }
    return unless manifest

    asset = asset_for(manifest, kind)
    return unless asset

    hash = entries.find { |entry| entry[:name] == plugin_name }&.fetch(:hash, nil)
    asset.with(hash: hash)
  end

  def self.asset_for(manifest, kind)
    relative_path = manifest.metadata.dig(:frontend, kind) || manifest.metadata.dig("frontend", kind.to_s)
    return if relative_path.blank? || manifest.plugin_root.blank?

    root = Pathname.new(manifest.plugin_root).realpath
    candidate = root.join(relative_path.to_s)
    resolved = candidate.realpath
    return unless resolved.file? && resolved.to_s.start_with?("#{root}/")

    Asset.new(plugin_name: manifest.name, kind: kind, path: resolved, content_type: CONTENT_TYPES.fetch(kind), hash: nil)
  rescue Errno::ENOENT, Errno::EACCES
    nil
  end
  private_class_method :asset_for

  def self.locale_assets(manifest)
    assets = []
    each_locale_path(manifest) do |kind, path|
      assets << Asset.new(plugin_name: manifest.name, kind:, path:, content_type: CONTENT_TYPES.fetch(:locale),
        hash: Digest::SHA256.file(path).hexdigest)
    end
    assets
  end
  private_class_method :locale_assets

  def self.each_locale_path(manifest)
    declarations = manifest.metadata.dig(:frontend, :i18n) || manifest.metadata.dig("frontend", "i18n") || []
    return [] if manifest.plugin_root.blank?

    root = Pathname.new(manifest.plugin_root).realpath
    Array(declarations).flat_map { |pattern| Dir.glob(root.join(pattern.to_s)) }.each do |path|
      resolved = Pathname.new(path).realpath
      next unless resolved.file? && resolved.to_s.start_with?("#{root}/")
      match = resolved.to_s.match(%r{/locales/(en|de|la)/([^/]+)\.json\z})
      next unless match

      yield "#{match[1]}:#{match[2]}", resolved
    rescue Errno::ENOENT, Errno::EACCES
      nil
    end
  rescue Errno::ENOENT, Errno::EACCES
    []
  end
  private_class_method :each_locale_path

  def self.enabled_manifests
    health = Syrus::PluginRegistry.health
    Syrus::PluginRegistry.all_plugins.select { |manifest| manifest.enabled? && health.healthy?(manifest.name) }
  end
  private_class_method :enabled_manifests

  def self.url_for(plugin_name, kind, hash)
    "/api/v1/app/plugin_frontends/#{CGI.escapeURIComponent(plugin_name)}/#{kind}?v=#{hash}"
  end
  private_class_method :url_for

  def self.locale_url_for(plugin_name, locale, namespace, hash)
    "/api/v1/app/plugin_frontends/#{CGI.escapeURIComponent(plugin_name)}/locales/#{locale}/#{CGI.escapeURIComponent(namespace)}?v=#{hash}"
  end
  private_class_method :locale_url_for
end
