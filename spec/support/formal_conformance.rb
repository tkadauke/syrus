require Rails.root.join("lib/syrus/formal_mirrors")

# Committed conformance fixtures (formal/ORACLE.md, Part 2). Every package's
# oracle writes `<package>/fixtures/<model>.json` as `{"model", "mode",
# "cases"}`, each case `{"input", "output"}`. Fixtures are found through the
# formal packages Syrus::FormalMirrors discovers (core, then each built-in
# plugin), never by globbing plugins/, so a deleted plugin's fixtures are
# simply absent.
module FormalConformance
  Fixture = Data.define(:model, :mode, :pairs) do
    # Each case's input and output in one Hash, for specs that read fields by
    # name. Input and output never share a key.
    def cases = pairs.map { |input, output| input.merge(output) }
  end

  module_function

  def fixture(name)
    path = fixture_path(name)
    data = JSON.parse(path.read)
    pairs = data.fetch("cases").map { |example| [ example.fetch("input"), example.fetch("output") ] }
    shared = pairs.flat_map { |input, output| input.keys & output.keys }.uniq
    raise ArgumentError, "#{path}: input and output share #{shared.join(', ')}" if shared.any?

    Fixture.new(model: data.fetch("model"), mode: data.fetch("mode"), pairs:)
  end

  def cases(name) = fixture(name).cases

  def fixture_path(name)
    paths = Syrus::FormalMirrors.manifests(Rails.root)
      .map(&:fixtures_dir).uniq
      .map { |fixtures_dir| Rails.root.join(fixtures_dir, "#{name}.json") }.select(&:file?)
    raise ArgumentError, "no committed fixture #{name}" if paths.empty?
    raise ArgumentError, "fixture #{name} is committed in several packages: #{paths.join(', ')}" if paths.size > 1

    paths.first
  end

  # Every committed fixture in every formal package.
  def all_fixture_paths
    Syrus::FormalMirrors.manifests(Rails.root).map(&:fixtures_dir).uniq.flat_map do |fixtures_dir|
      Rails.root.glob("#{fixtures_dir}/*.json")
    end
  end
end
