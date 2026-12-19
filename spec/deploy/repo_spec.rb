# frozen_string_literal: true

require_relative "deploy_helper"
require "open3"
require "tmpdir"

RSpec.describe Deploy::Repo do
  it "moves a release tag with a lease on the observed remote tag" do
    shell = instance_double(Deploy::Shell)
    reporter = Deploy::Reporter.new(out: StringIO.new, err: StringIO.new)
    repo = described_class.new(shell: shell, reporter: reporter)
    allow(repo).to receive(:sha).and_return("new-sha")
    allow(shell).to receive(:write)
    allow(shell).to receive(:read)
      .with([ "git", "ls-remote", "--tags", "origin", "refs/tags/production" ], label: "git")
      .and_return(Deploy::Shell::Result.new(argv: [], stdout: "old-sha\trefs/tags/production\n", stderr: "", status: 0))

    repo.move_release_tag("production")

    expect(shell).to have_received(:write)
      .with([ "git", "push", "--force-with-lease=refs/tags/production:old-sha", "origin", "production" ])
  end

  # Regression: Repo#release_version called ActiveSupport's `presence`. In this
  # suite something else usually has ActiveSupport loaded, so the specs passed,
  # while the real bin/deploy -- which loads no Rails -- crashed with
  # NoMethodError before building any image. Run the code the way the
  # executable does: in a fresh Ruby process with only lib/deploy loaded.
  it "reads release versions in a process without ActiveSupport" do
    Dir.mktmpdir do |dir|
      git = ->(*args) { system("git", "-C", dir, *args, out: File::NULL, err: File::NULL) || raise("git #{args.join(' ')} failed") }
      git.call("init", "-q")
      git.call("-c", "user.email=spec@example.com", "-c", "user.name=Spec", "commit", "-q", "--allow-empty", "-m", "initial")
      git.call("tag", "v1.2.3")

      script = <<~RUBY
        require_relative #{File.join(DeploySpec::ROOT, "lib/deploy/errors").inspect}
        Dir[#{File.join(DeploySpec::ROOT, "lib/deploy/*.rb").inspect}].sort.each { |path| require path }
        abort "ActiveSupport leaked into the deploy process" if "".respond_to?(:presence)
        reporter = Deploy::Reporter.new(out: StringIO.new, err: StringIO.new)
        repo = Deploy::Repo.new(shell: Deploy::Shell.new(reporter: reporter, chdir: #{dir.inspect}), reporter: reporter)
        puts repo.release_version
        puts repo.version_description
      RUBY

      out, err, status = Open3.capture3(RbConfig.ruby, "-rstringio", "-e", script, chdir: dir)

      expect(status).to be_success, err
      expect(out.lines.map(&:strip)).to eq([ "1.2.3", "1.2.3-0-g#{`git -C #{dir} rev-parse --short HEAD`.strip}" ])
    end
  end

  # --from-github and the GitHub build must name a commit by the same tag. A
  # bare --short scales with the object count, which differs between an
  # operator's checkout and a CI clone, so both use the fixed length.
  describe "a named revision (--from-github)" do
    around do |example|
      Dir.mktmpdir do |dir|
        @dir = dir
        git = ->(*args) { system("git", "-C", dir, *args, out: File::NULL, err: File::NULL) || raise("git #{args.join(' ')} failed") }
        git.call("init", "-q")
        2.times do |i|
          git.call("-c", "user.email=spec@example.com", "-c", "user.name=Spec", "commit", "-q", "--allow-empty", "-m", "commit #{i}")
        end
        example.run
      end
    end

    def repo(revision)
      reporter = Deploy::Reporter.new(out: StringIO.new, err: StringIO.new)
      described_class.new(shell: Deploy::Shell.new(reporter: reporter, chdir: @dir), reporter: reporter, revision: revision)
    end

    def rev(ref) = `git -C #{@dir} rev-parse #{ref}`.strip

    it "tags HEAD with the fixed-length SHA and knows it is deploying HEAD" do
      head = repo("HEAD")

      expect(head.sha).to eq(rev("HEAD")[0, described_class::GITHUB_TAG_LENGTH])
      expect(head.commit).to eq(rev("HEAD"))
      expect(head.deploying_head?).to be(true)
    end

    it "resolves another commit by any name and knows it is not HEAD" do
      previous = repo(rev("HEAD~1")[0, 7])

      expect(previous.commit).to eq(rev("HEAD~1"))
      expect(previous.sha).to eq(rev("HEAD~1")[0, 10])
      expect(previous.deploying_head?).to be(false)
    end

    it "fails readably for a commit this checkout does not have" do
      expect { repo("f" * 40).commit }.to raise_error(Deploy::Failure, /is not a commit in this checkout/)
    end
  end
end
