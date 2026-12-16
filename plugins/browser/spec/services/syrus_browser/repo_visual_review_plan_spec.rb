require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe SyrusBrowser::RepoVisualReviewPlan do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, default_branch: "main") }
  let(:job) { Factories.job_record(user: user, repository: repository, branch_name: "feature") }

  around do |example|
    @data_root = Pathname.new(Dir.mktmpdir("syrus-repo-visual-review-plan-data"))
    previous_root = ENV["SYRUS_DATA_ROOT"]
    ENV["SYRUS_DATA_ROOT"] = @data_root.to_s
    example.run
    ENV["SYRUS_DATA_ROOT"] = previous_root
    FileUtils.rm_rf(@data_root)
  end

  def loaded(config: nil, source: "none", note: nil)
    RepoDefaultBranchSyrusYml::Result.new(config: config, source: source, note: note)
  end

  def parse(yaml)
    SyrusYml.new(yaml).parse
  end

  def write_bare_clone(files:)
    work_dir = Dir.mktmpdir("syrus-repo-visual-review-plan-work")
    system("git", "init", "-q", "-b", "main", work_dir, exception: true)
    system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
    system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
    files.each do |path, content|
      full_path = File.join(work_dir, path)
      FileUtils.mkdir_p(File.dirname(full_path))
      File.write(full_path, content)
    end
    system("git", "-C", work_dir, "add", ".", exception: true)
    system("git", "-C", work_dir, "commit", "-q", "-m", "main", exception: true)

    clone_path = RepositoryBareClone.path_for(repository)
    FileUtils.mkdir_p(clone_path.dirname)
    system("git", "clone", "-q", "--bare", work_dir, clone_path.to_s, exception: true)
  ensure
    FileUtils.rm_rf(work_dir) if work_dir
  end

  def remove_nested_config_from_bare_clone
    work_dir = Dir.mktmpdir("syrus-repo-visual-review-plan-advance")
    clone_path = RepositoryBareClone.path_for(repository)
    system("git", "clone", "-q", clone_path.to_s, work_dir, exception: true)
    system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
    system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
    FileUtils.rm(Pathname.new(work_dir).join("apps/web/.syrus.yml"))
    system("git", "-C", work_dir, "add", ".", exception: true)
    system("git", "-C", work_dir, "commit", "-q", "-m", "remove nested config", exception: true)
    system("git", "-C", work_dir, "push", "-q", "origin", "main", exception: true)
  ensure
    FileUtils.rm_rf(work_dir) if work_dir
  end

  describe ".from_syrus_yml" do
    it "falls back to the always-on default when the shared loader has no config" do
      result = described_class.from_syrus_yml(loaded(note: "no GitHub credentials"))

      expect(result).to be_enabled
      expect(result.note).to eq("no GitHub credentials")
    end

    it "enables from the parsed config" do
      config = parse(<<~YAML)
        visual_review:
          enabled: true
          rounds: 2
      YAML

      result = described_class.from_syrus_yml(loaded(config: config, source: ".syrus.yml"))

      expect(result).to be_enabled
      expect(result.rounds).to eq(2)
      expect(result.source).to eq(".syrus.yml")
    end

    it "defers to the always-on default when the block is present but enabled is omitted" do
      config = parse(<<~YAML)
        visual_review:
          rounds: 3
      YAML

      result = described_class.from_syrus_yml(loaded(config: config, source: ".syrus.yml"))

      expect(result).to be_enabled
      expect(result.rounds).to eq(3)
      expect(result.source).to eq(".syrus.yml")
    end

    it "disables via explicit repository opt-out, overriding the always-on default" do
      config = parse(<<~YAML)
        visual_review:
          enabled: false
      YAML

      result = described_class.from_syrus_yml(loaded(config: config, source: ".syrus.yml"))

      expect(result).not_to be_enabled
      expect(result.source).to eq(".syrus.yml")
    end

    it "falls back to the always-on default when visual_review is not configured" do
      config = parse("prepare: []\n")

      result = described_class.from_syrus_yml(loaded(config: config, source: ".syrus.yml"))

      expect(result).to be_enabled
      expect(result.note).to eq("no visual_review configured")
    end
  end

  describe ".for_job" do
    it "resolves through RepoDefaultBranchSyrusYml.for_job" do
      fallback_job = instance_double(Job)
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(fallback_job).and_return(loaded(note: "GitHub client unavailable"))

      result = described_class.for_job(fallback_job)

      expect(result).to be_enabled
      expect(result.note).to eq("GitHub client unavailable")
    end

    it "uses one default-branch snapshot when a nested preview project opts in" do
      write_bare_clone(
        files: {
          ".syrus.yml" => "visual_review:\n  enabled: false\n",
          "README.md" => "unrelated repository content\n",
          "apps/web/.syrus.yml" => <<~YAML
            project:
              id: web
            preview:
              start: npm run dev
            visual_review:
              enabled: true
              rounds: 3
          YAML
        }
      )
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(job).and_return(
        loaded(config: parse("visual_review:\n  enabled: false\n"), source: ".syrus.yml")
      )
      git = GitRunner.new
      allow(GitRunner).to receive(:new).and_return(git)
      advanced = false
      allow(git).to receive(:run).and_wrap_original do |method, *args, **kwargs|
        output = method.call(*args, **kwargs)
        if args.include?("ls-tree") && !advanced
          advanced = true
          remove_nested_config_from_bare_clone
        end
        output
      end
      expect(Syrus::Host::TargetGraphCompiler).to receive(:compile).and_wrap_original do |method, checkout|
        expect(checkout.join(".syrus.yml")).to exist
        expect(checkout.join("apps/web/.syrus.yml")).to exist
        expect(checkout.join("README.md")).not_to exist
        method.call(checkout)
      end

      result = described_class.for_job(job)

      expect(result).to be_enabled
      expect(result.rounds).to eq(3)
      expect(result.source).to include(".syrus.yml", "project .syrus.yml")
    end

    it "reuses the nested project plan until the default branch advances" do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      write_bare_clone(
        files: {
          ".syrus.yml" => "visual_review:\n  enabled: false\n",
          "apps/web/.syrus.yml" => <<~YAML
            project:
              id: web
            preview:
              start: npm run dev
            visual_review:
              enabled: true
              rounds: 2
          YAML
        }
      )
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(job).and_return(
        loaded(config: parse("visual_review:\n  enabled: false\n"), source: ".syrus.yml")
      )
      allow(Syrus::Host::TargetGraphCompiler).to receive(:compile).and_call_original

      first = described_class.for_job(job)
      second = described_class.for_job(job)

      expect(first.rounds).to eq(2)
      expect(second).to eq(first)
      expect(Syrus::Host::TargetGraphCompiler).to have_received(:compile).once

      remove_nested_config_from_bare_clone

      expect(described_class.for_job(job)).not_to be_enabled
      expect(Syrus::Host::TargetGraphCompiler).to have_received(:compile).twice
    end
  end
end
