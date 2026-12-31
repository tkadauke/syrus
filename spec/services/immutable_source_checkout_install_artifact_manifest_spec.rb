require "rails_helper"
require "tmpdir"

# The manifest decides whether a prepared tree on a worker can be reused, so a
# Node binary it expects where npm never puts one makes every reuse fail.
RSpec.describe ImmutableSourceCheckout::InstallArtifactManifest do
  around do |example|
    Dir.mktmpdir("syrus-install-artifact-manifest") do |dir|
      @root = Pathname.new(dir)
      example.run
    end
  end

  attr_reader :root

  def write(relative, content = "")
    path = root.join(relative)
    FileUtils.mkdir_p(path.dirname)
    path.write(content)
  end

  def write_lock(packages)
    write("package.json", JSON.generate("name" => "app", "devDependencies" => {}))
    write("package-lock.json", JSON.generate("lockfileVersion" => 3, "packages" => { "" => { "name" => "app" } }.merge(packages)))
  end

  # npm's layout for a dependency that exists only nested under another package:
  # its executable is linked inside that package's own node_modules, never at
  # the top level.
  def install_typescript_and_a_nested_sass
    write_lock(
      "node_modules/typescript" => { "bin" => { "tsc" => "bin/tsc" } },
      "node_modules/@excalidraw/excalidraw" => {},
      "node_modules/@excalidraw/excalidraw/node_modules/sass" => { "bin" => { "sass" => "sass.js" } }
    )
    write("node_modules/typescript/package.json", JSON.generate("name" => "typescript", "bin" => { "tsc" => "bin/tsc" }))
    write("node_modules/.bin/tsc", "#!/bin/sh\n")
    write("node_modules/@excalidraw/excalidraw/node_modules/sass/package.json", JSON.generate("name" => "sass", "bin" => { "sass" => "sass.js" }))
    write("node_modules/@excalidraw/excalidraw/node_modules/.bin/sass", "#!/bin/sh\n")
  end

  it "accepts the tree npm installed when the lock has a package only nested under another" do
    install_typescript_and_a_nested_sass

    manifest = described_class.capture(root)

    expect(manifest.dig("node", "bins")).to eq(%w[
      node_modules/.bin/tsc
      node_modules/@excalidraw/excalidraw/node_modules/.bin/sass
    ].sort)
    expect(described_class.matches?(root, manifest)).to be(true)
  end

  it "still rejects the tree when the nested package's executable is missing" do
    install_typescript_and_a_nested_sass
    manifest = described_class.capture(root)

    FileUtils.rm_f(root.join("node_modules/@excalidraw/excalidraw/node_modules/.bin/sass"))

    expect(described_class.matches?(root, manifest)).to be(false)
  end

  it "expects a scoped package's single executable under the package's own name" do
    write_lock("node_modules/@acme/tool" => { "bin" => "cli.js" })
    write("node_modules/@acme/tool/package.json", JSON.generate("name" => "@acme/tool", "bin" => "cli.js"))
    write("node_modules/.bin/tool", "#!/bin/sh\n")

    manifest = described_class.capture(root)

    expect(manifest.dig("node", "bins")).to eq([ "node_modules/.bin/tool" ])
    expect(described_class.matches?(root, manifest)).to be(true)
  end

  it "names a scoped package's single executable the same way without a lock" do
    write("package.json", JSON.generate("name" => "app"))
    write("node_modules/@acme/tool/package.json", JSON.generate("name" => "@acme/tool", "bin" => "cli.js"))
    write("node_modules/.bin/tool", "#!/bin/sh\n")

    expect(described_class.capture(root).dig("node", "bins")).to eq([ "node_modules/.bin/tool" ])
  end
end
