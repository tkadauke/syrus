require "rails_helper"

RSpec.describe RuntimeRelay::SourceTree, :runtime_source do
  let!(:repo) { make_repo("App.swift" => "let a = 1", "bin/run.sh" => "#!/bin/sh", ".gitignore" => "ignored.txt\nbuild-out/\n") }

  after { FileUtils.rm_rf(repo) }

  def paths(tree = described_class.build(repo)) = tree.entries.map(&:path)

  it "ships tracked files at their current content, including uncommitted edits" do
    write_file(repo, "App.swift", "let a = 2")

    entry = described_class.build(repo).entries.find { |e| e.path == "App.swift" }

    expect(entry.sha256).to eq(Digest::SHA256.hexdigest("let a = 2"))
  end

  it "ships untracked files that are not git-ignored and skips ignored ones" do
    write_file(repo, "New.swift", "x")
    write_file(repo, "ignored.txt", "x")
    write_file(repo, "build-out/product", "x")

    expect(paths).to include("New.swift")
    expect(paths).not_to include("ignored.txt", "build-out/product")
  end

  it "propagates deletions by omitting files removed from the working tree" do
    File.delete(File.join(repo, "App.swift"))

    expect(paths).not_to include("App.swift")
    expect(paths).to include("bin/run.sh")
  end

  it "records the executable bit" do
    FileUtils.chmod(0o755, File.join(repo, "bin/run.sh"))

    expect(described_class.build(repo).entries.find { |e| e.path == "bin/run.sh" }.exec).to be true
  end

  describe "symlink swap races" do
    let(:secret) { Tempfile.new("outside-secret").tap { |f| f.write("TOP SECRET"); f.flush } }

    after { secret.close! }

    it "never reads an external file swapped in for a listed file during scanning" do
      real_lstat = File.method(:lstat)
      allow(File).to receive(:lstat) do |path, *rest|
        result = real_lstat.call(path, *rest)
        if path.to_s.end_with?("/App.swift")
          File.delete(path)
          File.symlink(secret.path, path)
        end
        result
      end

      tree = described_class.build(repo)

      expect(tree.entries.map(&:path)).not_to include("App.swift")
      expect(tree.entries.map(&:sha256)).not_to include(Digest::SHA256.hexdigest("TOP SECRET"))
    end

    it "refuses to open a file that became a symlink or resolves through a symlinked directory" do
      tree = described_class.build(repo)
      File.delete(File.join(repo, "App.swift"))
      File.symlink(secret.path, File.join(repo, "App.swift"))

      expect { tree.open_file("App.swift") { |file| file.read } }.to raise_error(described_class::UnsafePath)

      FileUtils.rm_rf(File.join(repo, "bin"))
      outside = Dir.mktmpdir
      File.write(File.join(outside, "run.sh"), "x")
      File.symlink(outside, File.join(repo, "bin"))
      expect { tree.open_file("bin/run.sh") { |file| file.read } }.to raise_error(described_class::UnsafePath)
    ensure
      FileUtils.rm_rf(outside) if outside
    end
  end

  describe "exclusions" do
    it "never ships .git, agent homes, Syrus private state, build products or credential-shaped files" do
      excluded = %w[
        .env .env.local .env.production .syrus/state.json .syrus/DerivedData/x/y .claude/settings.json .codex/auth.json
        .muse/memory.md Pods/DerivedData/a certs/server.pem keys/signing.key AuthKey_ABC.p8 cert.p12 id_rsa id_ed25519.pub
        .netrc credentials.json .build/debug/App sub/.env
      ]
      excluded.each { |path| write_file(repo, path, "secret") }
      write_file(repo, ".syrus.yml", "grade: []")

      shipped = paths

      expect(shipped & excluded).to be_empty
      expect(shipped).to include(".syrus.yml", "App.swift")
    end

    it "skips symlinks, including ones that point outside the tree" do
      File.symlink("/etc/passwd", File.join(repo, "passwd-link"))
      File.symlink("App.swift", File.join(repo, "alias.swift"))

      tree = described_class.build(repo)

      expect(tree.entries.map(&:path)).not_to include("passwd-link", "alias.swift")
      expect(tree.skipped[:symlink]).to eq(2)
    end
  end

  describe "fingerprint" do
    it "is deterministic" do
      expect(described_class.build(repo).fingerprint).to eq(described_class.build(repo).fingerprint)
    end

    it "changes on a one-byte edit to a dirty file while HEAD stays the same" do
      write_file(repo, "App.swift", "let a = 2")
      before = described_class.build(repo)
      write_file(repo, "App.swift", "let a = 3")
      after = described_class.build(repo)

      expect(after.head).to eq(before.head)
      expect(after.fingerprint).not_to eq(before.fingerprint)
    end

    it "changes when an untracked file appears or a file is deleted" do
      base = described_class.build(repo).fingerprint
      write_file(repo, "New.swift", "x")
      added = described_class.build(repo).fingerprint
      File.delete(File.join(repo, "New.swift"))
      File.delete(File.join(repo, "App.swift"))

      expect([ added, described_class.build(repo).fingerprint ]).not_to include(base)
      expect(added).not_to eq(base)
    end

    it "changes with the executable bit and with HEAD" do
      base = described_class.build(repo).fingerprint
      FileUtils.chmod(0o755, File.join(repo, "bin/run.sh"))
      mode = described_class.build(repo).fingerprint
      git!(repo, "add", "-A")
      git!(repo, "commit", "-q", "-m", "next")

      expect(mode).not_to eq(base)
      expect(described_class.build(repo).fingerprint).not_to eq(mode)
    end

    it "ignores changes to excluded files" do
      base = described_class.build(repo).fingerprint
      write_file(repo, ".env", "SECRET=1")
      write_file(repo, ".syrus/DerivedData/x", "1")

      expect(described_class.build(repo).fingerprint).to eq(base)
    end
  end

  describe "limits" do
    it "rejects a tree over the total size cap" do
      write_file(repo, "Big.bin", "a" * 100)

      size = described_class.build(repo).total_bytes
      expect(described_class.build(repo, max_total_bytes: size).total_bytes).to eq(size)
      expect { described_class.build(repo, max_total_bytes: size - 1) }.to raise_error(described_class::TooLarge)
    end

    it "rejects a file over the per-file cap" do
      write_file(repo, "Big.bin", "a" * 100)

      expect(paths(described_class.build(repo, max_file_bytes: 100))).to include("Big.bin")
      expect { described_class.build(repo, max_file_bytes: 99) }.to raise_error(described_class::TooLarge)
    end

    it "rejects a tree with too many files" do
      files = paths
      expect(paths(described_class.build(repo, max_files: files.size))).to match_array(files)
      expect { described_class.build(repo, max_files: files.size - 1) }.to raise_error(described_class::TooLarge)
    end

    it "rejects a directory that is not a git checkout" do
      Dir.mktmpdir { |dir| expect { described_class.build(dir) }.to raise_error(described_class::Unreadable) }
    end
  end

  describe ".validate_path!" do
    it "accepts ordinary relative paths" do
      expect { described_class.validate_path!("a/b/C.swift") }.not_to raise_error
    end

    [ "/etc/passwd", "../x", "a/../../x", "a//b", "./a", "a/.", "", ".git/config", "a/.git/hooks/x", ".env", "C:\\x".sub("\\", "") ].each do |path|
      it "rejects #{path.inspect}" do
        expect { described_class.validate_path!(path) }.to raise_error(described_class::Error)
      end
    end

    it "rejects non-strings and NUL bytes" do
      expect { described_class.validate_path!(nil) }.to raise_error(described_class::Error)
      expect { described_class.validate_path!("a\0b") }.to raise_error(described_class::Error)
    end
  end
end
