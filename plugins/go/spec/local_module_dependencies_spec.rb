require "rails_helper"
require "tmpdir"

RSpec.describe Go::LocalModuleDependencies do
  around do |example|
    Dir.mktmpdir("go-local-deps") do |dir|
      @root = Pathname.new(dir)
      example.run
    end
  end

  def write(path, contents)
    file = @root.join(path)
    FileUtils.mkdir_p(file.dirname)
    file.write(contents)
  end

  def dependencies(module_dir)
    described_class.new(workspace_root: @root, module_dir: module_dir)
  end

  it "resolves single-line and block local replaces relative to the module" do
    write("plugins/example/cli/go.mod", <<~GOMOD)
      module example.com/plugins/example/cli

      go 1.26.0

      replace github.com/acme/core/cli => ../../../cli // the core CLI

      replace (
      	example.com/shared v1.0.0 => ./internal/shared
      	"example.com/quoted" => "../../../lib/quoted"
      	example.com/fork => github.com/someone/fork v1.2.3
      	example.com/abs => /opt/elsewhere
      	example.com/escape => ../../../../outside
      )
    GOMOD

    expect(dependencies("plugins/example/cli").directories).to eq(
      %w[cli plugins/example/cli/internal/shared lib/quoted]
    )
  end

  it "returns nothing for a module without go.mod or replaces" do
    expect(dependencies("missing").directories).to eq([])

    write("svc/go.mod", "module example.com/svc\n\nrequire example.com/x v1.0.0\n")
    expect(dependencies("svc").directories).to eq([])
    expect(dependencies("svc").workspace_files).to eq([])
  end

  it "returns nothing without a readable workspace root" do
    expect(described_class.new(workspace_root: @root.join("nope"), module_dir: "svc").directories).to eq([])
  end

  it "adds go.work replaces and the go.work file only for workspace modules" do
    write("go.work", <<~GOWORK)
      go 1.26.0

      use (
      	./svc
      )

      replace example.com/lib => ./vendor/lib
    GOWORK
    write("svc/go.mod", "module example.com/svc\n")
    write("other/go.mod", "module example.com/other\n")

    expect(dependencies("svc").directories).to eq(%w[vendor/lib])
    expect(dependencies("svc").workspace_files).to eq(%w[go.work])
    expect(dependencies("other").directories).to eq([])
    expect(dependencies("other").workspace_files).to eq([])
  end
end
