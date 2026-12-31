module Navigation
  # Resolves the SPA translation references a plugin page declares (for example
  # "team_directory:nav_team") from the same locale files the browser loads, so
  # server-side search sees the text menus show. Nothing here reads a request.
  module FrontendText
    REFERENCE = /\A([a-z][a-z0-9_]{0,60}):([A-Za-z0-9_.-]{1,120})\z/
    FALLBACK_LOCALE = "en".freeze

    module_function

    def t(reference, plugin: nil, locale: I18n.locale)
      match = REFERENCE.match(reference.to_s) or return
      [ locale.to_s, FALLBACK_LOCALE ].uniq.each do |code|
        text = lookup(match[1], match[2], code, plugin)
        return text if text
      end
      nil
    end

    def lookup(namespace, key, locale, plugin)
      roots(plugin).each do |root|
        file = root.join("app/frontend/i18n/locales", locale, "#{namespace}.json")
        next unless file.file?

        value = strings(file).dig(*key.split(".")) rescue nil
        return value if value.is_a?(String) && value.present?
      end
      nil
    end

    # Parsed once per file version; locale files only change on deploy.
    def strings(file)
      @cache ||= {}
      stamp = file.mtime.to_f
      cached = @cache[file.to_s]
      return cached.last if cached && cached.first == stamp

      @cache[file.to_s] = [ stamp, JSON.parse(file.read) ]
      @cache[file.to_s].last
    end

    def roots(plugin)
      # A plugin's root is fixed for the life of the process.
      @plugin_roots ||= {}
      owner = plugin && (@plugin_roots[plugin.to_s] ||=
        Syrus::PluginRegistry.all_plugins.find { |record| record.name.to_s == plugin.to_s }&.plugin_root.then { |root| root && Pathname(root) })
      [ owner, Rails.root ].compact
    end
  end
end
