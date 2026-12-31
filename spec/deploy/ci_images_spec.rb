# frozen_string_literal: true

require_relative "deploy_helper"
require_relative "../support/deploy_git"
require "stringio"

RSpec.describe Deploy::CiImages do
  let(:commit) { "0123456789abcdef0123456789abcdef01234567" }
  let(:sha) { "0123456789" }
  let(:reporter) { Deploy::Reporter.new(out: StringIO.new, err: StringIO.new) }
  let(:repo) do
    Deploy::Repo.new(shell: DeploySpec::GitCheckout.new(commit), reporter:, revision: "HEAD")
  end
  let(:shell) { DeploySpec::FakeBuildShell.new }
  let(:deps_key) { Deploy::DockerfileStages.from_file(File.join(DeploySpec::ROOT, "Dockerfile")).digest("worker-deps") }
  let(:deps_image) { "ghcr.io/tkadauke/syrus-worker-deps:#{deps_key}" }

  # A runner's docker: buildx writes the pushed digest to its metadata file,
  # imagetools create makes a tag resolve, and every command is recorded.
  class DeploySpec::FakeBuildShell
    attr_reader :calls, :tags
    attr_accessor :fail_smoke, :fail_muse_smoke

    def initialize
      @calls = []
      @tags = {}
      @fail_smoke = false
      @fail_muse_smoke = false
    end

    def dry_run? = false

    def read(argv, **)
      @calls << argv
      if argv[0..3] == %w[docker buildx imagetools inspect]
        digest = tags[argv[4]]
        return digest ? ok(JSON.generate("digest" => digest)) : failed
      end
      ok("")
    end

    def stream_write(argv, **)
      @calls << argv
      if argv[0..3] == %w[docker buildx imagetools create]
        # The tag resolves to an index wrapping the pushed manifest, whose
        # digest is not the build's -- what the manifest must record.
        tags[argv[5]] = "sha256:#{Digest::SHA256.hexdigest(argv[6])}"
      elsif argv[0..2] == %w[docker buildx build]
        write_metadata(argv)
      end
      ok("")
    end

    def docker_lib(function, *args, **)
      @calls << [ function, *args.map(&:to_s) ]
      case function
      when "syrus_plugin_images"
        ok("plugins/git_mirror/container ghcr.io/tkadauke/syrus-plugin-git-mirror\n")
      when "syrus_docker_buildx_image"
        write_metadata(args)
        if (tag = args[args.index("--tag") + 1] if args.include?("--tag"))
          tags[tag] = "sha256:#{Digest::SHA256.hexdigest(tag)}"
        end
        ok("")
      when "syrus_worker_native_build_smoke"
        fail_smoke ? failed : ok("")
      when "syrus_muse_runtime_smoke"
        fail_muse_smoke ? failed : ok("")
      else ok("")
      end
    end

    def commands = calls.map { |argv| argv.join(" ") }

    private

    def write_metadata(args)
      index = args.index("--metadata-file")
      return unless index

      name = args[args.index("--output") + 1][/name=([^,]+)/, 1]
      File.write(args[index + 1], JSON.generate("containerimage.digest" => "sha256:#{Digest::SHA256.hexdigest(name)}"))
    end

    def ok(stdout) = Deploy::Shell::Result.new(argv: [], stdout: stdout, stderr: "", status: 0)
    def failed = Deploy::Shell::Result.new(argv: [], stdout: "", stderr: "", status: 1)
  end

  subject(:ci_images) do
    described_class.new(config: Deploy::Config.new(env: {}), repo: repo, shell: shell, reporter: reporter,
      release_cache_prefix: "ghcr.io/tkadauke/syrus-backend:buildcache")
  end

  def index_of(pattern)
    shell.commands.index { |command| command.match?(pattern) }
  end

  it "builds bin/deploy's image set under its registries and the GitHub tag, and records each digest" do
    manifest = ci_images.call

    expect(manifest).to include("schema" => 1, "commit" => commit, "tag" => sha, "platform" => "linux/amd64")
    expect(manifest["images"].keys).to contain_exactly(
      "ghcr.io/tkadauke/syrus", "ghcr.io/tkadauke/syrus-worker-dev", "ghcr.io/tkadauke/syrus-plugin-git-mirror"
    )
    manifest["images"].each do |registry, entry|
      expect(entry["digest"]).to eq(shell.tags["#{registry}:#{sha}"])
    end
    # The same Dockerfile targets a local deploy builds, with its version
    # metadata, and worker-dev on the digest-keyed toolchain image.
    expect(shell.commands).to include(a_string_starting_with("syrus_docker_buildx_image app #{sha} --version=1.2.3 --version-description=1.2.3-4-g0123456 --platform linux/amd64"))
    expect(shell.commands).to include(a_string_matching(/\Asyrus_docker_buildx_image worker-dev #{sha} .*--build-arg WORKER_DEPS_IMAGE=#{Regexp.escape(deps_image)}/))
    expect(shell.commands).to include(a_string_matching(/\Asyrus_docker_buildx_image worker-deps #{sha} .*--tag #{Regexp.escape(deps_image)} --push/))
  end

  it "reads the release cache but writes only its own" do
    ci_images.call

    app = shell.commands.find { |command| command.start_with?("syrus_docker_buildx_image app") }
    expect(app).to include("--cache-from type=registry,ref=ghcr.io/tkadauke/syrus-backend:buildcache-amd64")
    expect(app).to include("--cache-to type=registry,ref=ghcr.io/tkadauke/syrus:buildcache-deploy-amd64,mode=max,ignore-error=true")
    expect(shell.commands.grep(/--cache-to type=registry,ref=ghcr.io\/tkadauke\/syrus-backend/)).to be_empty
  end

  it "reuses an unchanged toolchain image instead of rebuilding it" do
    shell.tags[deps_image] = "sha256:#{"d" * 64}"

    ci_images.call

    expect(shell.commands.grep(/\Asyrus_docker_buildx_image worker-deps/)).to be_empty
  end

  it "checks the actual app and worker-dev images before tagging either one" do
    ci_images.call

    app_digest = "sha256:#{Digest::SHA256.hexdigest("ghcr.io/tkadauke/syrus")}"
    worker_digest = "sha256:#{Digest::SHA256.hexdigest("ghcr.io/tkadauke/syrus-worker-dev")}"
    muse_smoke = index_of(
      /\Asyrus_muse_runtime_smoke ghcr.io\/tkadauke\/syrus@#{app_digest} ghcr.io\/tkadauke\/syrus-worker-dev@#{worker_digest}\z/
    )
    first_tag = index_of(/\Adocker buildx imagetools create --tag /)
    last_build = shell.commands.rindex { |command| command.match?(/\A(syrus_docker_buildx_image|docker buildx build) /) }
    expect(muse_smoke).to be > last_build
    expect(first_tag).to be > muse_smoke
  end

  it "leaves no tag behind when the smoke check fails" do
    shell.fail_smoke = true

    expect { ci_images.call }.to raise_error(Deploy::Failure)
    expect(shell.commands).to include(a_string_starting_with("syrus_worker_native_build_smoke "))
    expect(shell.commands.grep(/imagetools create/)).to be_empty
  end

  it "leaves no tag behind when Muse differs between app and worker-dev" do
    shell.fail_muse_smoke = true

    expect { ci_images.call }.to raise_error(Deploy::Failure)
    expect(shell.commands).to include(a_string_starting_with("syrus_muse_runtime_smoke "))
    expect(shell.commands.grep(/imagetools create/)).to be_empty
  end

  # A hosted runner's disk cannot hold the build cache and the pulled worker
  # image at once; the dedicated self-hosted runner keeps its cache warm.
  describe "the local build cache before the smoke check" do
    def prunes = shell.commands.grep(/\Adocker buildx prune/)

    it "is dropped entirely by default" do
      ci_images.call

      expect(prunes).to eq([ "docker buildx prune --all --force" ])
      expect(index_of(/\Adocker buildx prune/)).to be < index_of(/\Adocker pull /)
    end

    it "keeps all but its week-old entries when asked to" do
      kept = described_class.new(config: Deploy::Config.new(env: {}), repo: repo, shell: shell, reporter: reporter,
        release_cache_prefix: "ghcr.io/tkadauke/syrus-backend:buildcache", keep_build_cache: true)

      kept.call

      expect(prunes).to eq([ "docker buildx prune --force --filter until=168h" ])
      expect(shell.commands).to include(a_string_matching(/\Asyrus_worker_native_build_smoke /))
    end
  end

  it "never moves :latest -- that is the deploy's to move" do
    ci_images.call

    expect(shell.commands.grep(/:latest/)).to be_empty
  end

  describe "the cluster image set" do
    let(:root) { "registry.internal.green-acres.estate/tkadauke" }
    let(:config) do
      Deploy::Config.new(env: {
        "WORKER_DEV_REGISTRY" => "#{root}/syrus-backend",
        "WORKER_DEPS_REGISTRY" => "#{root}/syrus-worker-deps",
        "SYRUS_PLUGIN_REGISTRY_ROOT" => root
      })
    end
    let(:cluster_tag) { "v20261231180438-#{sha}" }

    subject(:cluster) do
      described_class.new(config:, repo:, shell:, reporter:, image_set: "cluster",
        release_cache_prefix: "ghcr.io/tkadauke/syrus-backend:buildcache", keep_build_cache: true)
    end

    it "builds one image for web and workers plus the plugin images, tagged <sha> and v<landing time>-<sha>" do
      manifest = cluster.call

      expect(manifest).to include("image_set" => "cluster", "tag" => sha, "cluster_tag" => cluster_tag)
      # The fake shell names every plugin under ghcr; the backend comes from
      # the cluster registry root.
      expect(manifest["images"].keys).to contain_exactly(
        "#{root}/syrus-backend", "ghcr.io/tkadauke/syrus-plugin-git-mirror"
      )
      manifest["images"].each do |registry, entry|
        expect(entry["digest"]).to eq(shell.tags["#{registry}:#{sha}"])
        expect(shell.tags["#{registry}:#{cluster_tag}"]).to eq(entry["digest"])
      end
      expect(shell.commands.grep(/\Asyrus_docker_buildx_image app /)).to be_empty
      expect(shell.commands).to include(a_string_matching(
        /\Asyrus_docker_buildx_image worker-dev #{sha} .*--build-arg WORKER_DEPS_IMAGE=#{Regexp.escape(root)}\/syrus-worker-deps:#{deps_key}/
      ))
    end

    it "smoke-tests the worker image before tagging, with no second image to compare Muse against" do
      cluster.call

      native = index_of(/\Asyrus_worker_native_build_smoke #{Regexp.escape(root)}\/syrus-backend@/)
      expect(native).to be < index_of(/\Adocker buildx imagetools create --tag /)
      expect(shell.commands.grep(/syrus_muse_runtime_smoke/)).to be_empty
    end

    it "leaves no tag behind when the smoke check fails" do
      shell.fail_smoke = true

      expect { cluster.call }.to raise_error(Deploy::Failure)
      expect(shell.commands.grep(/imagetools create/)).to be_empty
    end

    it "never moves a channel tag" do
      cluster.call

      expect(shell.commands.grep(/:(latest|deployed|nightly)\b/)).to be_empty
    end
  end

  it "refuses an image set it does not know" do
    expect do
      described_class.new(config: Deploy::Config.new(env: {}), repo:, shell:, reporter:, image_set: "release")
    end.to raise_error(ArgumentError, /unknown image set/)
  end
end
