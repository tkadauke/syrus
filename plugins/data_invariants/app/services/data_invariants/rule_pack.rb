module DataInvariants
  # Source-controlled releases only. Loading never touches a target or runs SQL.
  class RulePack
    class Invalid < StandardError; end
    class Conflict < StandardError; end
    class Incompatible < StandardError; end

    ROOT = File.expand_path("../../../config/rule_packs", __dir__)
    KEY = /\A[a-z][a-z0-9_-]{0,49}\z/
    FIELDS = %w[id sql identity_columns discriminator_column parameters pagination cursor consistency settings confirm_same_identity].freeze

    attr_reader :id, :version, :checksum, :adapter

    # The registry filters both sides of the hosted point. Derive the
    # namespace from the registered owner so a contribution cannot shadow
    # another plugin's release or a built-in pack.
    def self.root_for(id)
      owner = id[/\A(?:plugin|search)_(.+)\z/, 1]
      return ROOT unless owner

      entries = Syrus::Host::PluginRegistry.providers_with_owner_for("data_invariants:rule_pack")
      providers = entries.select { |name, _| name == owner }
      return unless providers.one?

      # Registry manifests can lag a disable in another process. Bypass
      # the Rails query cache too, including between pages of a long scan.
      enabled = Rule.uncached do
        [ "data_invariants", owner ].uniq.all? do |name|
          Syrus::Host::PluginRecords.find_by_name(name)&.effective_enabled?
        end
      end
      return unless enabled

      provider = providers.first.last
      provider.const_get(:INVARIANT_PACK_ROOT, false) if Module === provider && provider.const_defined?(:INVARIANT_PACK_ROOT, false)
    end

    private_class_method :root_for

    def self.available?(id)
      !root_for(id).nil?
    end

    def self.load(id, version:)
      raise Invalid unless String === id && KEY.match?(id) && Integer === version && version.positive?

      path = File.join(root_for(id) || raise(Invalid), id, "v#{version}.json")
      bytes = File.binread(path)
      checksum = Digest::SHA256.hexdigest(bytes)
      raise Invalid unless File.read("#{path}.sha256").strip == checksum

      new(id, version, checksum, JSON.parse(bytes, allow_duplicate_key: false))
    rescue SystemCallError, JSON::ParserError
      raise Invalid, cause: nil
    end

    def initialize(id, version, checksum, manifest)
      raise Invalid unless Hash === manifest && manifest.keys.sort == %w[adapter format id rules version]
      raise Invalid unless manifest.values_at("format", "id", "version").eql?([ 1, id, version ])

      @id = manifest.fetch("id").freeze
      @version = version
      @checksum = checksum.freeze
      @adapter = manifest.fetch("adapter").freeze
      # Search lives in a separate SQLite database. Its releases are
      # available for offline conformance only, never as a live target.
      offline = id.start_with?("search_")
      adapters = offline ? [ "sqlite" ] : Target::EXTERNAL_ADAPTERS
      raise Invalid unless adapters.include?(adapter)

      rules = manifest.fetch("rules")
      raise Invalid unless Array === rules && rules.any?

      @definitions = {}
      rules.each do |entry|
        raise Invalid unless Hash === entry && (entry.keys - FIELDS).empty?
        key = entry["id"]
        raise Invalid unless String === key && KEY.match?(key) && !@definitions.key?(key)
        raise Invalid unless [ true, false ].include?(entry.fetch("confirm_same_identity", false))

        if offline
          raise Invalid unless entry["identity_columns"] == [ "row_id" ] && entry["consistency"] == "snapshot"
          raise Invalid unless entry["settings"].is_a?(Hash) && entry["settings"]["evidence_columns"] == []
          raise Invalid unless entry["pagination"].is_a?(Hash)
          tokens = []
          Database::Statement.compile(entry["sql"], [], tokens: tokens) { "?" }
          Keyset.new(entry.merge("adapter" => adapter, "max_rows" => 5000), tokens)
          @definitions[key] = entry
          next
        end

        draft = entry.except("id", "confirm_same_identity").symbolize_keys
        # Resolve omitted limits against a fresh rule so the same release
        # has the same settings on fresh installs and upgrades.
        rule = Rule.new(target: Target.new(adapter: adapter))
        RuleDefinition.draft(rule, adapter: adapter, **draft)
        draft[:settings] = rule.attributes.slice(*Rule::VERSION_SETTINGS)
        @definitions[key] = [ draft, entry.fetch("confirm_same_identity", false) ]
      end
    rescue ArgumentError, Database::Rejected
      raise Invalid, cause: nil
    end
    private_class_method :new

    def search_rules
      raise Incompatible unless adapter == "sqlite"
      raise Invalid unless self.class.available?(id)

      @definitions.values.deep_dup
    end

    def install!(target:, context:)
      raise Invalid unless self.class.available?(id)
      raise Incompatible if adapter == "sqlite"

      target = Target.find(target.id)
      raise Incompatible unless Database.adapter_for(target).dialect(target) == adapter

      ActionPolicy.new(context).authorize!(target, :edit, :test)
      existing = inventory(target)
      previous = existing.values.first&.evaluation&.fetch("pack")
      if previous
        raise Conflict if previous.fetch("version") > version
        if previous.fetch("version") == version
          raise Conflict unless previous.fetch("checksum") == checksum && existing.keys.sort == @definitions.keys.sort

          return existing.values
        end
      end

      writes = @definitions.sort.map do |key, (draft, confirmed)|
        prior = existing[key]
        rule = prior&.rule || target.rules.build(name: "#{id}/#{key}")
        candidate = RuleVersions.new(rule: rule, context: context, expected_number: prior&.number || 0,
          adapter: target.adapter, **draft)
        candidate.prepare!(reset: false, confirm_same_identity: confirmed,
          pack: { "id" => id, "version" => version, "checksum" => checksum, "rule_id" => key })
      end
      Rule.transaction do
        # Publication, activation and scheduling all lock the rule before its target.
        Rule.lock.order(:id).find(existing.values.map(&:rule_id)) if existing.any?
        target.lock!
        raise Conflict unless inventory(target) == existing

        raise Invalid unless self.class.available?(id)

        writes.map(&:call)
      end
    end

    private

    # Reserve a target-scoped namespace. Never adopt hand-written rules, drop
    # omitted identities or overwrite an operator's intervening publication.
    def inventory(target)
      prefix = "#{id}/"
      members = target.rules.where("name LIKE ? ESCAPE '!'", "#{Rule.sanitize_sql_like(prefix, '!')}%").order(:id)
      return {} if members.load.empty?

      latest = RuleVersion.where(rule_id: members.map(&:id)).group(:rule_id).select("rule_id, MAX(number)")
      by_rule = RuleVersion.where("(rule_id, number) IN (?)", latest).index_by(&:rule_id)
      releases = Set.new
      versions = members.to_h do |rule|
        key = rule.name.delete_prefix(prefix)
        current = by_rule[rule.id]
        current.rule = rule if current
        pack = current&.evaluation&.dig("pack")
        raise Conflict unless @definitions.key?(key) && pack && pack.values_at("id", "rule_id") == [ id, key ]

        releases << pack.values_at("version", "checksum")
        [ key, current ]
      end
      raise Conflict if releases.size > 1

      versions
    end
  end
end
