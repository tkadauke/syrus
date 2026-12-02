module BuildCache
  module XcodeCompilerCas
    # Typed projection of Xcode cache remarks. SDK/module work is kept apart
    # from project compilation so a warm SDK cannot inflate useful hit rates.
    class Metrics
      CATEGORIES = %w[sdk_module project_swift project_clang project_objc unknown].freeze

      HIT = /(?:compilation cache|cache).*(?:hit|reused)/i
      MISS = /(?:compilation cache|cache).*(?:miss|not found)/i

      def self.parse(text)
        counters = CATEGORIES.to_h { |category| [ category, { "hits" => 0, "misses" => 0 } ] }
        text.to_s.each_line do |line|
          outcome = HIT.match?(line) ? "hits" : (MISS.match?(line) ? "misses" : nil)
          next unless outcome

          counters.fetch(category_for(line))[outcome] += 1
        end

        {
          "schema" => "xcode_compilation_cache_metrics/v1",
          "categories" => counters,
          "project" => aggregate(counters.values_at("project_swift", "project_clang", "project_objc")),
          "sdk_module" => aggregate([ counters.fetch("sdk_module") ])
        }
      end

      def self.category_for(line)
        return "sdk_module" if line.match?(/\b(?:SDK|module|pcm|swiftmodule)\b/i)
        return "project_objc" if line.match?(/objective-c|\.m(?:m)?\b/i)
        return "project_swift" if line.match?(/swift|\.swift\b/i)
        return "project_clang" if line.match?(/clang|\.(?:c|cc|cpp|cxx)\b/i)

        "unknown"
      end
      private_class_method :category_for

      def self.aggregate(groups)
        hits = groups.sum { |group| group.fetch("hits") }
        misses = groups.sum { |group| group.fetch("misses") }
        total = hits + misses
        { "hits" => hits, "misses" => misses, "hit_rate" => total.zero? ? nil : (hits.fdiv(total) * 100).round(2) }
      end
      private_class_method :aggregate
    end
  end
end
