require "rails_helper"

RSpec.describe Mockups::ScratchDirectory do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let(:workspace_root) { Pathname.new(Dir.mktmpdir("syrus-preview-tools")) }
  let(:scratch) { described_class.new(chat_session, 7) }

  before do
    allow(ChatWorkspace).to receive(:path_for).and_call_original
    allow(ChatWorkspace).to receive(:path_for).with(chat_session).and_return(workspace_root)
  end

  after { FileUtils.rm_rf(workspace_root) }

  describe "#root" do
    it "scopes to previews/<panel_id> under the chat workspace" do
      expect(scratch.root).to eq(workspace_root.join("previews", "7"))
    end
  end

  describe "#write" do
    it "creates the file, including parent directories" do
      scratch.write("css/app.css", "body { color: red; }")

      expect(File.read(workspace_root.join("previews", "7", "css", "app.css"))).to eq("body { color: red; }")
    end

    it "overwrites an existing file" do
      scratch.write("index.html", "<h1>v1</h1>")
      scratch.write("index.html", "<h1>v2</h1>")

      expect(File.read(workspace_root.join("previews", "7", "index.html"))).to eq("<h1>v2</h1>")
    end

    it "rejects a path that escapes the scratch directory via .." do
      expect { scratch.write("../../etc/passwd", "pwned") }.to raise_error(described_class::InvalidPath)
    end

    it "rejects an absolute path" do
      expect { scratch.write("/etc/passwd", "pwned") }.to raise_error(described_class::InvalidPath)
    end

    it "rejects a blank path" do
      expect { scratch.write("", "content") }.to raise_error(described_class::InvalidPath)
    end

    it "rejects a path with a symlinked directory component" do
      outside = Pathname.new(Dir.mktmpdir("syrus-preview-outside"))
      FileUtils.mkdir_p(scratch.root)
      FileUtils.ln_s(outside.to_s, scratch.root.join("linked-dir").to_s)

      expect { scratch.write("linked-dir/secret.txt", "pwned") }.to raise_error(described_class::InvalidPath)
      expect(outside.join("secret.txt").exist?).to be(false)
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end

    it "rejects an existing symlinked file" do
      outside = Pathname.new(Dir.mktmpdir("syrus-preview-outside"))
      File.write(outside.join("secret.txt").to_s, "secret")
      FileUtils.mkdir_p(scratch.root)
      FileUtils.ln_s(outside.join("secret.txt").to_s, scratch.root.join("secret-link.txt").to_s)

      expect { scratch.write("secret-link.txt", "pwned") }.to raise_error(described_class::InvalidPath)
      expect(File.read(outside.join("secret.txt").to_s)).to eq("secret")
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end

    it "rejects content over the size limit" do
      huge = "a" * (described_class::MAX_FILE_BYTES + 1)

      expect { scratch.write("index.html", huge) }.to raise_error(described_class::InvalidPath)
      expect(scratch.exist?("index.html")).to be(false)
    end
  end

  describe "#edit" do
    before { scratch.write("index.html", "<h1>hello</h1>") }

    it "replaces a unique old_string with new_string" do
      scratch.edit("index.html", "hello", "goodbye")

      expect(File.read(workspace_root.join("previews", "7", "index.html"))).to eq("<h1>goodbye</h1>")
    end

    # Regression: new_string went through String#sub/gsub, which treat
    # backslash sequences in the replacement (\0, \&, \\, \', \`) specially,
    # so JavaScript or regex text in a mockup was written altered.
    [
      'a.replace(/\\/g, "\\\\")',
      'insert \0 and \& here',
      "trailing backslash \\"
    ].each do |replacement|
      it "writes new_string literally: #{replacement.inspect}" do
        scratch.edit("index.html", "hello", replacement)

        expect(File.read(workspace_root.join("previews", "7", "index.html"))).to eq("<h1>#{replacement}</h1>")
      end
    end

    it "writes new_string literally with replace_all" do
      scratch.write("dup.html", "one one")

      scratch.edit("dup.html", "one", '\0\\', replace_all: true)

      expect(File.read(workspace_root.join("previews", "7", "dup.html"))).to eq('\0\\ \0\\')
    end

    it "raises when old_string is not found" do
      expect { scratch.edit("index.html", "missing", "x") }.to raise_error(described_class::InvalidPath)
      expect(scratch.root.join("index.html").read).to eq("<h1>hello</h1>")
    end

    it "raises when old_string is not unique and replace_all is not set" do
      scratch.write("dup.html", "one one")

      expect { scratch.edit("dup.html", "one", "two") }.to raise_error(described_class::InvalidPath)
      expect(scratch.root.join("dup.html").read).to eq("one one")
    end

    it "replaces every occurrence when replace_all is true" do
      scratch.write("dup.html", "one one")

      scratch.edit("dup.html", "one", "two", replace_all: true)

      expect(File.read(workspace_root.join("previews", "7", "dup.html"))).to eq("two two")
    end

    it "raises when the file does not exist yet" do
      expect { scratch.edit("missing.html", "a", "b") }.to raise_error(described_class::InvalidPath)
      expect(scratch.exist?("missing.html")).to be(false)
    end

    it "rejects an existing symlinked file" do
      outside = Pathname.new(Dir.mktmpdir("syrus-preview-outside"))
      File.write(outside.join("secret.txt").to_s, "hello")
      FileUtils.ln_s(outside.join("secret.txt").to_s, scratch.root.join("secret-link.txt").to_s)

      expect { scratch.edit("secret-link.txt", "hello", "goodbye") }.to raise_error(described_class::InvalidPath)
      expect(File.read(outside.join("secret.txt").to_s)).to eq("hello")
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end
  end

  describe "#exist?" do
    it "is true for a written file" do
      scratch.write("index.html", "hi")

      expect(scratch.exist?("index.html")).to be true
    end

    it "is false for a missing file" do
      expect(scratch.exist?("missing.html")).to be false
    end

    it "is false (not raising) for a path outside the scratch directory" do
      expect(scratch.exist?("../../etc/passwd")).to be false
    end

    it "is false for a symlink to a file outside the scratch directory" do
      outside = Pathname.new(Dir.mktmpdir("syrus-preview-outside"))
      File.write(outside.join("secret.txt").to_s, "secret")
      FileUtils.mkdir_p(scratch.root)
      FileUtils.ln_s(outside.join("secret.txt").to_s, scratch.root.join("secret-link.txt").to_s)

      expect(scratch.exist?("secret-link.txt")).to be false
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end
  end

  describe "#files" do
    it "returns an empty hash when nothing has been written" do
      expect(scratch.files).to eq({})
    end

    it "returns every written file keyed by its relative path" do
      scratch.write("index.html", "<h1>hi</h1>")
      scratch.write("css/app.css", "body {}")

      expect(scratch.files.keys.sort).to eq(%w[css/app.css index.html])
      expect(File.read(scratch.files["index.html"])).to eq("<h1>hi</h1>")
    end

    it "omits symlinks that point outside the scratch directory" do
      outside = Pathname.new(Dir.mktmpdir("syrus-preview-outside"))
      File.write(outside.join("secret.txt").to_s, "secret")
      FileUtils.mkdir_p(scratch.root)
      FileUtils.ln_s(outside.join("secret.txt").to_s, scratch.root.join("secret-link.txt").to_s)

      expect(scratch.files).to eq({})
    ensure
      FileUtils.rm_rf(outside.to_s) if outside
    end
  end
end
