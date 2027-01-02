module Admin
  class PluginPagesPayload
    def as_json(*)
      {
        pages: Syrus::Plugin::Surface.contributions(:admin_pages)
          .flat_map { |provider| pages_for(provider) }
          .sort_by { |page| [ page[:order].to_i, page[:label].to_s ] }
      }
    end

    private

    def pages_for(provider)
      Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :admin_page, provider:, operation: :admin_pages, on_decline: []
      ) do
        Array(provider.admin_pages).filter_map { |page| page_payload(page) }
      end)
    end

    def page_payload(page)
      page = page.to_h.symbolize_keys
      return unless Navigation::Target.safe_path?(page[:path].to_s)
      return if page[:authorize_path] && !page[:authorize_path].call(page[:path])

      plugin = page[:component].to_s.split("/").first
      translations = {}
      translate = ->(key) { translations[key] ||= Navigation::FrontendText.t(key, plugin:) if key }
      declarations = page[:settings]
      declarations = declarations.call if declarations.respond_to?(:call)
      settings = Array(declarations).filter_map do |entry|
        field = entry.to_h.symbolize_keys
        next unless /\A[a-zA-Z0-9_.-]+\z/.match?(field[:id].to_s)
        label = translate.call(field[:label_key]) or next
        context = translate.call(field[:context_key]) || Navigation::Target.text(field[:context])
        { id: field[:id].to_s, label:, context: }.compact
      end
      {
        settings: settings.uniq { |field| field[:id] },
        **Navigation::Page.metadata(page[:navigation]),
        id: page.fetch(:id).to_s,
        label: translate.call(page[:label_key]) || page.fetch(:label).to_s,
        label_key: page[:label_key].presence&.to_s,
        path: page.fetch(:path).to_s,
        paths: Array(page[:paths].presence || page[:path]).map(&:to_s),
        component: page[:component].presence&.to_s,
        order: page[:order].to_i,
        group_id: page[:group_id].presence&.to_s
      }
    end
  end
end
