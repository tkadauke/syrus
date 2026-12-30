# frozen_string_literal: true

class SchemaCoverage
  class Rules
    attr_reader :entries

    def initialize
      @entries = {}
    end

    def add(table, family, key, predicate, source)
      name = "#{table}_#{family}_#{key}"
      id = name.size <= 50 ? name : "#{name[0, 37]}_#{Digest::SHA256.hexdigest(name)[0, 12]}"
      sql = predicate.is_a?(Hash) ? predicate : { sqlite: predicate, mysql: predicate }
      queries = sql.transform_values { |condition| "SELECT s.id AS row_id FROM #{table} s WHERE #{condition}" }
      entry = entries[id] ||= { table:, family:, key:, sources: [], sql: queries }
      raise "Conflicting candidates for #{name}" unless entry[:sql] == queries && entry[:key] == key
      entry[:sources] |= [ source ]
    end

    def check(table, name, expression)
      # Consume entire single-quoted literals so embedded double quotes stay intact.
      mysql = expression.gsub(/'(?:''|[^'])*'|"((?:""|[^"])*)"/) do |token|
        identifier = Regexp.last_match(1)
        next token unless identifier

        "`#{identifier.gsub('""', '"').gsub("`", "``")}`"
      end
      add(table, "check", name, { sqlite: "NOT (#{expression})", mysql: "NOT (#{mysql})" }, "db/schema.rb")
    end

    def orphan(table, column, parent, pk, source)
      add(table, "orphan", column, "s.#{column} IS NOT NULL AND NOT EXISTS " \
        "(SELECT 1 FROM #{parent} p WHERE p.#{pk} = s.#{column})", source)
    end

    def typed_orphan(table, type, column, name, parent, pk, source)
      add(table, "typed_orphan", "#{column}_#{parent}", "s.#{type} = '#{name}' AND s.#{column} IS NOT NULL " \
        "AND NOT EXISTS (SELECT 1 FROM #{parent} p WHERE p.#{pk} = s.#{column})", source)
    end

    def pair(table, type, column, source)
      add(table, "pair", column, "(s.#{type} IS NULL) <> (s.#{column} IS NULL)", source)
    end

    def counter(table, column, parent, pk, cache, source)
      add(parent, "counter", cache, "s.#{cache} IS NULL OR s.#{cache} <> " \
        "(SELECT COUNT(*) FROM #{table} c WHERE c.#{column} = s.#{pk})", source)
    end

    def unique(table, index, source = "db/schema.rb")
      keys = index.columns.map { |column| "d.#{column} = s.#{column}" }.join(" AND ")
      # Both sides must qualify for a partial index. Equality already skips
      # nullable keys, which can legitimately occur more than once.
      keys += " AND (#{index.where})" if index.where
      duplicate = "EXISTS (SELECT 1 FROM #{table} d WHERE d.id <> s.id AND #{keys})"
      duplicate = { sqlite: "(#{index.where}) AND #{duplicate}" } if index.where
      add(table, "unique", index.name, duplicate, source)
    end

    def natural(table, keys, insensitive, source)
      conditions = keys.map { |key| "d.#{key} = s.#{key}" }
      conditions[0] = "LOWER(d.#{keys.first}) = LOWER(s.#{keys.first})" if insensitive
      add(table, "natural", keys.join("_"),
        "EXISTS (SELECT 1 FROM #{table} d WHERE d.id <> s.id AND #{conditions.join(" AND ")})", source)
    end

    def domain(table, column, values, source, allow_blank: false)
      literals = values.uniq.sort.map { |v| v.is_a?(Integer) ? v : "'#{v.gsub("'", "''")}'" }.join(", ")
      predicate = "s.#{column} NOT IN (#{literals})"
      mysql = values.first.is_a?(String) ? "BINARY #{predicate}" : predicate
      if allow_blank
        predicate = "TRIM(s.#{column}) <> '' AND #{predicate}"
        mysql = "TRIM(s.#{column}) <> '' AND #{mysql}"
      end
      add(table, "domain", column, { sqlite: predicate, mysql: }, source)
    end
  end
end
