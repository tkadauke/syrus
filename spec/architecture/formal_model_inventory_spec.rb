require "rails_helper"
require Rails.root.join("lib/syrus/formal_mirrors")

# Every Lean model is watched (formal/INTEGRATION.md, layer 2). A model that no
# mirrors.yml names is a proof about code nobody is told about when it
# changes, so each Lean file of every package is either a model entry, with
# the code it mirrors, or declared infrastructure (a proof library, example
# worlds, shared definitions) with a note saying what it is. The oracle
# plumbing every package has by convention is exempt
# (Syrus::FormalMirrors.model_files).
RSpec.describe "Formal model inventory" do
  root = Rails.root
  manifests = Syrus::FormalMirrors.manifests(root)
  entries = Syrus::FormalMirrors.models(root)

  # Models whose conformance is still `pending`: they are watched for drift,
  # but nothing yet checks that they answer what the code answers. Building a
  # check lowers this; a new model starts with one instead.
  pending_ceiling = 60

  it "names every Lean model in a mirrors.yml, or declares it infrastructure" do
    missing = manifests.uniq(&:models_dir).flat_map do |manifest|
      package_manifests = manifests.select { |candidate| candidate.models_dir == manifest.models_dir }
      named = entries.select { |entry| entry.manifest.models_dir == manifest.models_dir }.map(&:model)
      infrastructure = package_manifests.flat_map { |candidate| Syrus::FormalMirrors.infrastructure(root, candidate) }.map { |item| item["path"] }
      (Syrus::FormalMirrors.model_files(root, manifest) - named - infrastructure).map { |file| "#{manifest.models_dir}/#{file}" }
    end

    expect(missing).to be_empty, <<~MESSAGE
      These Lean files are in no mirrors.yml, so nothing notices when the code they describe changes:
        #{missing.join("\n  ")}
      Add each to its package's mirrors.yml with the methods (or constants, or Go/TypeScript functions) it mirrors and a
      conformance block, or list it under `infrastructure:` with a note if it mirrors no code at all.
    MESSAGE
  end

  it "declares only existing infrastructure, each with a note, and none of it also a model" do
    bad = manifests.uniq(&:models_dir).flat_map do |manifest|
      package_manifests = manifests.select { |candidate| candidate.models_dir == manifest.models_dir }
      named = entries.select { |entry| entry.manifest.models_dir == manifest.models_dir }.map(&:model)
      package_manifests.flat_map { |candidate| Syrus::FormalMirrors.infrastructure(root, candidate) }.filter_map do |item|
        path = "#{manifest.models_dir}/#{item['path']}"
        next "#{path} does not exist" unless root.join(path).file?
        next "#{path} has no note" if item["note"].to_s.strip.empty?

        "#{path} is both a model and infrastructure" if named.include?(item["path"])
      end
    end
    expect(bad).to be_empty, bad.join("\n")
  end

  it "watches some code for every model" do
    expect(Syrus::FormalMirrors).to receive(:mirrors).once.and_call_original
    mirrors = Syrus::FormalMirrors.mirrors(root)
    watched_model_paths = mirrors.each_with_object({}) { |mirror, paths| paths[mirror.model_path] = true }
    unwatched = entries.reject { |entry| watched_model_paths.key?(entry.model_path) }

    expect(unwatched.map(&:model_path)).to be_empty, "these models mirror nothing, so no change is ever flagged"
  end

  it "explains every pending model" do
    unexplained = entries.select { |entry| entry.conformance.mode == "pending" && entry.conformance.note.to_s.strip.empty? }
    expect(unexplained.map(&:model_path)).to be_empty,
      "a pending model says in `note:` what its conformance check would compare"
  end

  it "only lowers the number of models without a conformance check" do
    pending = entries.count { |entry| entry.conformance.mode == "pending" }

    expect(pending).to be <= pending_ceiling, <<~MESSAGE
      #{pending} models are pending, more than the #{pending_ceiling} allowed. Give the new model a conformance check
      (fixture, sampled or simulator, formal/ORACLE.md) or a `none` reason.
    MESSAGE
  end

  describe Syrus::FormalMirrors do
    it "treats oracle plumbing, Oracle/ directories and a plugin package's root file as not models" do
      Dir.mktmpdir do |dir|
        package = Pathname.new(dir).join("plugins/gizmos/formal")
        %w[GizmoModel.lean GizmoModel/Turn.lean GizmoModel/Oracle.lean GizmoModel/Conformance.lean
           GizmoModel/Oracle/Main.lean .lake/build/X.lean].each do |file|
          package.join(file).dirname.mkpath
          package.join(file).write("")
        end
        manifest = described_class::Manifest.new(path: "plugins/gizmos/formal/mirrors.yml", base: "plugins/gizmos",
          models_dir: "plugins/gizmos/formal")

        expect(described_class.model_files(dir, manifest)).to eq([ "GizmoModel/Turn.lean" ])
      end
    end
  end
end
