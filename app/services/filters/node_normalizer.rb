module Filters
  module NodeNormalizer
    module_function

    def normalize(node)
      Filters::Ast.serialize(Filters::Ast.parse(normalize_hash(node)))
    rescue ArgumentError
      nil
    end

    def top_level_nodes(tree)
      hash = normalize_hash(tree)
      return [] unless hash
      return hash.fetch("and").filter_map { |child| normalize_hash(child) } if hash["and"].is_a?(Array)

      [ hash ]
    end

    def fingerprint(node)
      Digest::SHA256.hexdigest(JSON.generate(canonical_value(node)))
    end

    def canonical_value(value)
      case value
      when Hash
        value.transform_keys(&:to_s).sort.to_h { |key, child| [ key, canonical_value(child) ] }
      when Array
        value.map { |child| canonical_value(child) }
      else
        value
      end
    end

    def normalize_hash(value)
      value.deep_stringify_keys if value.is_a?(Hash)
    end
    private_class_method :canonical_value, :normalize_hash
  end
end
