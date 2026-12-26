module Monitors
  module TemplateRenderer
    TOKEN = /\{\{\s*([a-z][a-z0-9_]*)\s*\}\}/

    def self.variables(value)
      case value
      when String then value.scan(TOKEN).flatten
      when Hash then value.values.flat_map { |item| variables(item) }
      when Array then value.flat_map { |item| variables(item) }
      else []
      end.uniq.sort
    end

    def self.call(value, variables)
      case value
      when String
        match = value.match(/\A#{TOKEN}\z/)
        return variables.fetch(match[1]) if match
        value.gsub(TOKEN) { variables.fetch(Regexp.last_match(1)).to_s }
      when Hash then value.transform_values { |item| call(item, variables) }
      when Array then value.map { |item| call(item, variables) }
      else value
      end
    end
  end
end
