module Navigation
  module Page
    def self.metadata(options)
      return {} unless options.is_a?(Hash)

      children = Array(options[:children]).first(40).filter_map do |child|
        next unless child.is_a?(Hash) && Target.safe_path?(child[:path])
        next unless child[:id].is_a?(String) && Catalog::PART.match?(child[:id]) && Target.text(child[:labelKey])

        fields(child).merge(id: child[:id], path: child[:path], labelKey: child[:labelKey], order: child[:order].to_i)
      end
      { navigation: fields(options).merge(children: children.sort_by { |child| [ child[:order], child[:id] ] }) }
    end

    def self.fields(options)
      { aliasKeys: Array(options[:aliasKeys]).grep(String).first(12),
        descriptionKey: Target.text(options[:descriptionKey]), icon: Target.text(options[:icon]) }.compact
    end
  end
end
