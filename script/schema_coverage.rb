# frozen_string_literal: true

require_relative "schema_coverage/migrations"
require_relative "schema_coverage/rules"
require_relative "schema_coverage/review"

class SchemaCoverage
  # Structural coverage must have evidence. Other dispositions require a
  # human explanation even when the table has no application model.
  def self.classifications(policies, tables)
    policies.each do |name, policy|
      raise "Unknown table #{name}" unless tables.include?(name)
      unless %w[semantic framework_internal external excluded].include?(policy["classification"]) &&
          %w[owner reason].all? { |key| policy[key].is_a?(String) && !policy[key].strip.empty? }
        raise "Invalid classification, owner or reason for #{name}"
      end
    end
    policies.transform_values(&:symbolize_keys)
  end

  def self.build(db)
    models = ActiveRecord::Base.descendants.select do |model|
      next unless model.name
      file = Object.const_source_location(model.name)&.first
      file&.start_with?("#{Rails.root}/app/models/", "#{Rails.root}/plugins/")
    end
    migrations = Migrations.new.scan(Dir["plugins/*/db/migrate/*.rb"])
    schema = Migrations.new.scan([ "db/schema.rb" ])
    files = new(db, migrations, schema, models.sort_by(&:name)).generate
    review = Review.new(models, JSON.parse(files.fetch("coverage.json")), db:, queries: JSON.parse(files.fetch("sqlite.json")).fetch("rules"))
    review.check!(YAML.safe_load_file("script/schema_coverage/exclusions.yml"))
    files["inventory.json"] = JSON.pretty_generate(review.signatures) + "\n"
    files
  end

  def initialize(db, migrations, schema, models)
    @db, @migrations, @schema, @models = db, migrations, schema, models
    @rules = Rules.new
    @tables = schema.sources.keys.sort.to_h { |table| [ table, db.columns(table).index_by(&:name) ] }
    @policies = self.class.classifications(YAML.safe_load_file(File.join(__dir__, "schema_coverage/classifications.yml")), @tables.keys)
    # Semantic checks supplement the structural candidates for the same table.
    @semantic, @policies = @policies.partition { |_, policy| policy[:classification] == "semantic" }.map(&:to_h)
    @manifest = {}
  end

  def generate
    missing = @migrations.sources.keys - @tables.keys
    raise "Plugin tables missing from schema: #{missing.join(", ")}" if missing.any?
    @tables.each do |table, columns|
      sources = @migrations.sources[table].uniq.sort
      entry = @manifest[table] = { models: [], plugin_migrations: sources }
      if @policies.key?(table)
        entry.merge!(@policies.fetch(table))
        next
      end
      raise "Missing row identity for #{table}" unless @db.primary_key(table) == "id"
      required = columns.values.reject(&:null).map(&:name).sort - [ "id" ]
      if required.any?
        predicates = {
          sqlite: required.map { |key| "s.#{@db.quote_column_name(key)} IS NULL" }.join(" OR "),
          mysql: required.map { |key| "s.#{key} IS NULL" }.join(" OR ")
        }
        @rules.add(table, "required", "columns", predicates, "db/schema.rb")
      end
      @db.indexes(table).select(&:unique).each { |index| @rules.unique(table, index) }
      @db.check_constraints(table).each do |check|
        @rules.check(table, check.name, check.expression)
      end
    end
    @models.each { |model| inspect_model(model) }
    declared_references
    saved_connections if @tables.dig("data_invariants_targets", "connection_id")
    registries
    render
  end

  private

  def saved_connections
    table = "data_invariants_targets"
    source = "Data Invariants saved database profiles"
    { "connection_id" => "credential_id", "replica_connection_id" => "replica_credential_id" }.each do |column, credential|
      @rules.orphan(table, column, "mysql_connections", "id", source)
      @rules.add(table, "binding", column, "(s.#{column} IS NULL) <> (s.#{credential} IS NULL) OR " \
        "EXISTS (SELECT 1 FROM mysql_connections p WHERE p.id = s.#{column} AND " \
        "(p.engine <> s.adapter OR p.credential_store_credential_id IS NULL OR p.credential_store_credential_id <> s.#{credential}))", source)
    end
  end

  def declared_references
    associations = @rules.entries.values.filter_map do |rule|
      [ rule[:table], rule[:key] ] if %w[orphan pair].include?(rule[:family])
    end.to_set
    @tables.each do |table, columns|
      next if @policies.key?(table)
      (@schema.references[table] + @migrations.references[table]).each do |column, parent, pk, path|
        next unless columns.key?(column)
        # An explicit Rails reference may omit the target. Only use the
        # convention if no reflection resolves it and it isn't polymorphic.
        unless parent
          next if associations.include?([ table, column ])
          name = column.delete_suffix("_id")
          next if columns.key?("#{name}_type")
          parent = name.pluralize
        end
        @rules.orphan(table, column, parent, pk, path) if @tables.dig(parent, pk)
      end
    end
  end

  def inspect_model(model)
    return if model.abstract_class? || model < SearchRecord
    table = model.table_name
    @manifest.fetch(table)[:models] << model.name
    return if @policies.key?(table)
    columns = @tables.fetch(table)
    natural_keys(model, table, columns)
    polymorphic_targets(model, table)
    model.reflect_on_all_associations(:belongs_to).each do |relation|
      source = "#{model.name}.#{relation.name}"
      column = relation.foreign_key
      next unless columns.key?(column)
      if relation.polymorphic?
        columns.fetch(relation.foreign_type)
        @rules.pair(table, relation.foreign_type, column, source)
      else
        parent = relation.klass.table_name
        pk = relation.association_primary_key.to_s
        next unless @tables.dig(parent, pk)
        @rules.orphan(table, column, parent, pk, source)
        if relation.options[:counter_cache] && !@policies.key?(parent)
          cache = relation.counter_cache_column
          @tables.fetch(parent).fetch(cache)
          @rules.counter(table, column, parent, pk, cache, source)
        end
      end
      if columns[column].null && !relation.options.fetch(:optional, !model.belongs_to_required_by_default)
        @rules.add(table, "required", column, "s.#{column} IS NULL", source)
      end
    end
    model.defined_enums.each do |column, mapping|
      @rules.domain(table, column, mapping.values.compact, "#{model.name}.enum") if columns.key?(column)
    end
    if model.respond_to?(:aasm)
      @rules.domain(table, model.aasm.attribute_name.to_s, model.aasm.states.map { |state| state.name.to_s }, "#{model.name}.aasm")
    end
    # A scoped subclass can narrow the domain for its own rows only.
    # DatabaseProfile, for example, also stores non-MySQL profiles.
    return if model.base_class != model && model.base_class.table_name == table && model.default_scopes?

    model.validators.grep(ActiveModel::Validations::InclusionValidator).each do |validator|
      next if validator.options.keys.intersect?(%i[if unless on])
      values = validator.options[:in]
      next unless values.is_a?(Array) && values.any? && values.all?(String)
      validator.attributes.map(&:to_s).each do |column|
        next unless columns.key?(column) && !model.defined_enums.key?(column)
        # The MySQL compatibility subclass restricts only its own scoped rows.
        next if model.name == "MysqlConnection" && column == "engine"

        @rules.domain(table, column, values, "#{model.name}.inclusion", allow_blank: validator.options[:allow_blank])
      end
    end
  end

  def polymorphic_targets(model, parent)
    model.reflect_on_all_associations.each do |relation|
      next unless relation.options[:as] && !relation.options[:through]
      table = relation.klass.table_name
      next if @policies.key?(table) || !@tables.dig(table, relation.foreign_key)
      type = relation.type
      @tables.fetch(table).fetch(type)
      @rules.typed_orphan(table, type, relation.foreign_key, model.polymorphic_name,
        parent, relation.active_record_primary_key, "#{model.name}.#{relation.name}")
    end
  end

  def natural_keys(model, table, columns)
    model.validators.grep(ActiveRecord::Validations::UniquenessValidator).each do |validator|
      next if validator.options.keys.intersect?(%i[if unless on conditions])
      validator.attributes.each do |attribute|
        keys = [ attribute, *validator.options[:scope] ].map(&:to_s)
        next unless (keys - columns.keys).empty?
        insensitive = validator.options[:case_sensitive] == false
        index = @db.indexes(table).find { |i| i.unique && !i.where && i.columns.sort == keys.sort }
        source = "#{model.name}.uniqueness"
        if index && !insensitive
          @rules.unique(table, index, source)
        else
          @rules.natural(table, keys, insensitive, source)
        end
      end
    end
  end

  def registries
    registry = Syrus::PluginRegistry
    providers = registry.registered_names.flat_map do |name|
      registry.manifest_providers_for(registry.registered_manifest(name), :workflow_kinds)
    end
    [ [ Job::Kind, "jobs", "kind", :job_kinds ],
      [ Workflow::TriggerKind, "workflows", "trigger_kind", :trigger_kinds ],
      [ Step::Kind, "steps", "kind", :step_kinds ] ].each do |registry_class, table, column, method|
      next if @policies.key?(table)
      values = registry_class::BUILT_IN_ENTRIES.map(&:kind)
      providers.each do |provider|
        next unless provider.respond_to?(method)
        values.concat(provider.public_send(method).map { |attrs| attrs.to_h.symbolize_keys.fetch(:kind) })
      end
      @rules.domain(table, column, values.map(&:to_s), registry_class.name)
    end
  end

  # Keep each rule on one line so a changed predicate produces a local diff.
  def compact_json(**attributes)
    JSON::Fragment.new(JSON.generate(attributes, space: " "))
  end

  def render
    entries = @rules.entries.sort.to_h
    by_table = entries.group_by { |_, rule| rule[:table] }
    @manifest.each do |table, entry|
      next if entry[:classification]
      candidates = by_table[table].to_h
      entry.merge!(@semantic.fetch(table)) if @semantic.key?(table)
      raise "Unclassified table #{table}" if candidates.empty? && !entry[:classification]
      entry[:classification] ||= "structural"
      entry[:rules] = candidates.transform_values do |rule|
        compact_json(family: rule[:family], key: rule[:key], sources: rule[:sources].sort, adapters: rule[:sql].keys.sort)
      end
      entry[:unresolved_ids] = @tables[table].keys.grep(/_id\z/).sort -
        candidates.values.select { |rule| %w[orphan pair].include?(rule[:family]) }.pluck(:key)
    end
    special = @models.filter_map do |model|
      if model.abstract_class?
        { model: model.name, classification: "framework_internal", owner: "Syrus", reason: "Abstract record base" }
      elsif model < SearchRecord
        { model: model.name, classification: "external", owner: "Search", reason: "Separate search database" }
      end
    end
    files = { "coverage.json" => JSON.pretty_generate({ format: 1, tables: @manifest, other_models: special }) + "\n" }
    %i[mysql sqlite].each do |adapter|
      rules = entries.filter_map do |id, rule|
        sql = rule[:sql][adapter]
        next unless sql
        @db.execute("EXPLAIN #{sql}") if adapter == :sqlite
        compact_json(id:, sql:, identity_columns: [ "row_id" ])
      end
      files["#{adapter}.json"] = JSON.pretty_generate({ format: 1, status: "candidate", adapter:, rules: }) + "\n"
    end
    files
  end
end
