require "rails_helper"

# Conformance for SourceInstallSafety.lean. The committed sampled fixture
# deterministically draws path families; variants expand each family into
# nested, Unicode, traversal, excluded-name, symlink-parent, and digest cases.
RSpec.describe "SourceInstallSafety model conformance", :runtime_source do
  cases = FormalConformance.cases("source_install_safety")

  def sampled_path(kind, variant)
    leaf = "file-#{variant}.txt"
    case kind
    when "ordinary" then variant.even? ? leaf : "Sources/#{variant}/#{leaf}"
    when "unicode" then [ "café/δ-#{variant}.txt", "ソース/文件-#{variant}.txt" ][variant % 2]
    when "traversal" then [ "../escape-#{variant}", "a/../../escape-#{variant}", "a//#{leaf}", "./#{leaf}" ][variant % 4]
    when "absolute" then variant.even? ? "/tmp/#{leaf}" : "C:#{leaf}"
    when "excluded" then [ ".git/#{leaf}", "a/.syrus/#{leaf}", ".build/#{leaf}", "DerivedData/#{leaf}" ][variant % 4]
    when "credential" then [ ".env", ".env.local", "keys/#{leaf}.pem", "id_rsa_#{variant}", "credentials.json", ".netrc" ][variant % 6]
    when "symlink_parent" then "linked/#{leaf}"
    when "wrong_digest" then "digest/#{leaf}"
    else raise "unknown source path kind #{kind.inspect}"
    end
  end

  it "contains every required path family" do
    expect(cases.map { |example| example.fetch("kind") }.uniq).to contain_exactly(
      "ordinary", "traversal", "absolute", "excluded", "credential", "unicode", "symlink_parent", "wrong_digest"
    )
  end

  cases.each_with_index do |example, index|
    it "matches generated path case #{index}: #{example.fetch('kind')} variant #{example.fetch('variant')}" do
      root = Dir.mktmpdir("source-install-conformance")
      store = RuntimeRelay::SourceStore.new(root: root)
      session = "sample"
      kind = example.fetch("kind")
      path = sampled_path(kind, example.fetch("variant"))
      content = "sample-content-#{index}"
      digest = Digest::SHA256.hexdigest(content)
      entry = { "path" => path, "sha256" => digest, "size" => content.bytesize, "exec" => false }
      staging = Pathname.new(root).join(session, "staging-test")
      FileUtils.mkdir_p(staging)

      if %w[traversal absolute excluded credential].include?(kind)
        expect { store.send(:validate_manifest!, [ entry ]) }.to raise_error(RuntimeRelay::SourceTree::Error)
        expect(example.fetch("installed")).to be false
        next
      end

      expect { store.send(:validate_manifest!, [ entry ]) }.not_to raise_error
      incoming = store.send(:incoming_dir, session)
      FileUtils.mkdir_p(incoming)
      File.binwrite(incoming.join(digest), kind == "wrong_digest" ? "wrong" : content)
      if kind == "symlink_parent"
        outside = Pathname.new(root).join("outside")
        FileUtils.mkdir_p(outside)
        File.symlink(outside, staging.join("linked"))
      end

      placement = lambda do
        store.send(:place_file, entry, staging, staging.realpath.to_s, session, {}, {}, { "linked" => 0, "written" => 0 })
      end
      if example.fetch("installed")
        expect(&placement).not_to raise_error
        destination = staging.join(path)
        expect(destination.realpath.to_s).to start_with("#{staging.realpath}/")
        expect(RuntimeRelay::SourceTree.excluded?(path)).to be false
        expect(Digest::SHA256.file(destination).hexdigest).to eq(digest)
        expect(RuntimeRelay::SourceTree.fingerprint_for(head: "sample", entries: [ entry ])).to match(RuntimeRelay::SourceTree::SHA256)
      else
        expect(&placement).to raise_error(RuntimeRelay::SourceStore::Tampered)
        expect(Pathname.new(root).join("outside", File.basename(path))).not_to exist if kind == "symlink_parent"
      end
    ensure
      FileUtils.rm_rf(root) if root
    end
  end
end
