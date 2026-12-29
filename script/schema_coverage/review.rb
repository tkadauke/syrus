# frozen_string_literal: true

class SchemaCoverage
  # Keep the things we cannot infer independently reviewed. Regenerating
  # candidates must never silently grant a new exception.
  class Review
    def initialize(models, coverage, db:, queries:)
      @db = db
      @queries = queries.to_h { |query| [ query.fetch("id"), query.fetch("sql") ] }
      @models = models
      @tables = coverage.fetch("tables")
    end

    # Optional columns, non-unique indexes and data-only migrations may
    # change without altering any generated SQL. Keep those changes visible.
    def signatures
      definitions = File.read("db/schema.rb").scan(/^  create_table "([^"]+)"(.*?)^  end$/m).to_h
      raise "Schema inventory mismatch" unless definitions.keys.sort == @tables.keys.sort

      {
        tables: definitions.sort.to_h.transform_values { |body| Digest::SHA256.hexdigest(body) },
        migrations: Dir["plugins/*/db/migrate/*.rb"].sort.to_h { |path| [ path, Digest::SHA256.file(path).hexdigest ] }
      }
    end

    def inventory
      sources = @tables.values.flat_map { |entry| entry.fetch("plugin_migrations") }
      associations = @tables.values.flat_map do |entry|
        entry.fetch("rules", {}).values.flat_map { |rule| rule.fetch("sources") }
      end.to_set
      unmatched = @models.reject(&:abstract_class?).flat_map do |model|
        model.reflect_on_all_associations.filter_map do |reflection|
          name = "#{model.name}.#{reflection.name}"
          next if associations.include?(name)

          options = reflection.options.slice(:class_name, :foreign_key, :primary_key, :through, :source, :as, :polymorphic, :optional)
          "#{name} #{reflection.macro} #{options.sort.to_h.to_json}"
        end
      end
      {
        "associations" => unmatched.sort,
        "optional_attributes" => optional_attributes,
        "identifiers" => @tables.flat_map { |name, entry| entry.fetch("unresolved_ids", []).map { |id| "#{name}.#{id}" } },
        "migrations" => (Dir["plugins/*/db/migrate/*.rb"] - sources).sort
      }
    end

    # A nullable attribute with no predicate must be consciously reviewed.
    # Group by table so even a large schema has a readable exception list.
    def optional_attributes
      @tables.filter_map do |table, entry|
        next unless entry.key?("rules")

        covered = entry.fetch("rules").keys.flat_map do |id|
          @queries.fetch(id).scan(/\bs\."?(\w+)/).flatten
        end
        columns = @db.columns(table).select(&:null).reject do |column|
          covered.include?(column.name) || column.name.end_with?("_id")
        end
        next if columns.empty?

        "#{table} #{columns.sort_by(&:name).map { |column| "#{column.name}(#{column.sql_type})" }.join(' ')}"
      end
    end

    def check!(exceptions)
      expected = inventory
      raise "Unknown exclusion families" unless exceptions.keys.sort == expected.keys.sort

      expected.each do |family, concepts|
        listed = exceptions.fetch(family).flat_map do |group|
          raise "Unjustified #{family} exclusion" unless %w[owner reason].all? { |key| group[key].is_a?(String) && group[key].strip.present? }
          group.fetch("items")
        end
        missing = concepts - listed
        stale = listed - concepts
        duplicates = listed.tally.select { |_, count| count > 1 }.keys
        next if missing.empty? && stale.empty? && duplicates.empty?

        raise "#{family}: uncovered #{missing.inspect}, stale #{stale.inspect}, duplicate #{duplicates.inspect}"
      end
    end
  end
end
