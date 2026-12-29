require "rails_helper"

RSpec.describe "Bundled invariant releases" do
  let(:root) { Pathname(DataInvariants::RulePack::ROOT) }
  let(:tables) { read_json(Rails.root.join("db/invariant_candidates/coverage.json")).fetch("tables") }

  def read_json(file)
    JSON.parse(file.read, allow_duplicate_key: false)
  end

  def releases(directory)
    files = directory.glob("**/*.json") - [ directory.join("coverage.json") ]
    expect(directory.glob("**/*.sha256").map(&:to_s)).to match_array(files.map { |file| "#{file}.sha256" })
    files.flat_map do |file|
      pack = read_json(file)
      prefix = "#{pack.fetch('id')}/v#{pack.fetch('version')}"
      expect(file).to eq(directory.join("#{prefix}.json"))
      expect(File.read("#{file}.sha256").strip).to eq(Digest::SHA256.file(file).hexdigest)
      expect(pack.fetch("rules")).not_to be_empty
      pack.fetch("rules").map { |rule| [ "#{prefix}/#{rule.fetch('id')}", rule.fetch("sql") ] }
    end
  end

  it "matches every built-in rule to semantic evidence or an explicit list of source tables" do
    links = read_json(root.join("coverage.json"))
    subjects = []
    tables.each do |name, entry|
      next unless entry.fetch("classification") == "semantic"

      refs = entry.fetch("reason").scan(%r{([\w-]+/v\d+/[\w-]+) — \S}).flatten
      expect(refs).not_to be_empty, name
      refs.each { |ref| subjects << [ ref, name ] }
    end
    rules = releases(root)
    expect(rules.map(&:first)).to match_array(links.keys + subjects.map(&:first))
    rules.each do |ref, sql|
      # Bundled queries use literal, unquoted table names and named CTEs.
      ctes = sql.scan(/(\w+)\s+AS\s*\(/i).flatten
      sources = sql.scan(/\b(?:FROM|JOIN)\s+(\w+)/i).flatten.uniq - ctes
      expect(sources).not_to be_empty, ref
      expect(sources - tables.keys).to be_empty, ref
      if links.key?(ref)
        expect(links.fetch(ref)).to match_array(sources), ref
      else
        expect(subjects).to include([ ref, sql[/FROM (\w+) x/, 1] ])
      end
    end
  end

  it "matches plugin owners, table subjects and versioned references in both directions" do
    Rails.root.glob("plugins/*/config/invariant_packs").each do |directory|
      owner = directory.parent.parent.basename.to_s
      manifest = read_json(directory.join("coverage.json"))
      expect(manifest.fetch("owner")).to eq(owner)
      links = manifest.fetch("tables")
      rules = releases(directory)
      expect(rules.map(&:first)).to match_array(links.values)
      rules.each do |ref, sql|
        expect(ref).to match(%r{\A(?:plugin|search)_#{Regexp.escape(owner)}/})
        table = links.key(ref)
        expect(sql[/FROM (\w+) x/, 1]).to eq(table), ref
        expect(tables).to have_key(table) unless ref.start_with?("search_")
      end
    end
  end
end
