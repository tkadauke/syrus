# frozen_string_literal: true

require_relative "deploy_helper"
require_relative "../support/deploy_git"
require "open3"

RSpec.describe Deploy::CLI do
  def parse(*argv, env: {})
    described_class.parse(argv, env: env)
  end

  it "deploys both clusters by default" do
    config = parse
    expect([ config.staging, config.production ]).to eq([ true, true ])
  end

  it "narrows to one cluster" do
    expect(parse("--staging").production).to be(false)
    expect(parse("--production").staging).to be(false)
  end

  it "takes --build-only and --skip-build" do
    expect(parse("--build-only").build_only).to be(true)
    expect(parse("--skip-build").skip_build).to be(true)
  end

  it "implies --skip-build for --dry-run" do
    config = parse("--dry-run")
    expect(config.dry_run).to be(true)
    expect(config.skip_build).to be(true)
  end

  it "rejects an unknown argument rather than ignoring it" do
    expect { parse("--prod") }.to raise_error(Deploy::UsageError)
  end

  # Exit 2 for "you asked wrong" so a wrapper can tell it from a failed deploy.
  it "exits 2 on a usage error" do
    expect { parse("--prod") }.to raise_error(Deploy::UsageError) { |error|
      expect(error.exit_status).to eq(2)
    }
  end

  it "answers --help without building a config" do
    expect(parse("--help")).to eq(:help)
    expect(parse("-h")).to eq(:help)
  end

  describe "the usage text" do
    it "documents every flag the parser accepts" do
      %w[--staging --production --build-only --skip-build --dry-run].each do |flag|
        expect(described_class::USAGE).to include(flag)
      end
    end

    # The two timeouts an operator actually reaches for when a deploy stalls.
    it "names the migration budgets and their defaults" do
      expect(described_class::USAGE).to include("MIGRATION_START_TIMEOUT", "MIGRATION_RUN_TIMEOUT")
    end

    it "points at the fallback" do
      expect(described_class::USAGE).to include("bin/deploy-legacy")
    end
  end
end

RSpec.describe "bin/deploy" do
  let(:root) { DeploySpec::ROOT }

  it "runs and prints its usage" do
    stdout, stderr, status = Open3.capture3(File.join(root, "bin/deploy"), "--help", chdir: root)

    expect(status).to be_success, stderr
    expect(stdout).to include("build this revision and roll it out")
  end

  it "refuses an unknown flag with exit 2" do
    _stdout, stderr, status = Open3.capture3(File.join(root, "bin/deploy"), "--nope", chdir: root)

    expect(status.exitstatus).to eq(2)
    expect(stderr).to include("unknown argument: --nope")
  end

  # The fallback the rewrite is allowed to exist because of. It has to stay
  # runnable, and it has to keep taking the same flags, or "use the old one"
  # is not an option an operator can actually take at the moment they need it.
  describe "the bash fallback" do
    it "is still present and executable" do
      expect(File.executable?(File.join(root, "bin/deploy-legacy"))).to be(true)
    end

    it "still answers the same flags" do
      stdout, stderr, status = Open3.capture3("bash", File.join(root, "bin/deploy-legacy"), "--help", chdir: root)

      expect(status).to be_success, stderr
      %w[--staging --production --build-only --skip-build --dry-run].each do |flag|
        expect(stdout).to include(flag)
      end
    end
  end

  # lib/deploy is bin/deploy's implementation, not application code: it runs on
  # an operator's machine, loads no Rails, and a web pod has no business
  # holding the code that replaces it.
  it "is excluded from the application's autoload paths" do
    application = File.read(File.join(root, "config/application.rb"), encoding: "UTF-8")

    expect(application).to match(/autoload_lib\(ignore: %w\[[^\]]*\bdeploy\b/)
  end

  # Nothing under lib/deploy may reach for Rails, or bin/deploy stops working
  # on a machine that cannot boot the app -- which is most of the machines it
  # has to work on.
  it "loads nothing from Rails" do
    offenders = Dir[File.join(root, "lib/deploy/*.rb")].select do |path|
      code = File.readlines(path, encoding: "UTF-8").grep_v(/\A\s*#/).join
      code.match?(/\bRails\.|ActiveSupport|require ["']rails/)
    end

    expect(offenders).to be_empty
  end
end

RSpec.describe Deploy::CLI, "--from-github" do
  def parse(*argv, env: {})
    described_class.parse(argv, env: env)
  end

  it "deploys HEAD's GitHub-built images when no SHA follows" do
    config = parse("--production", "--from-github")

    expect(config.from_github).to be(true)
    expect(config.github_revision).to eq("HEAD")
    expect(config.skip_build).to be(false)
    expect(config.clusters.map(&:label)).to eq([ "production" ])
  end

  it "takes the SHA as the next argument, or after =, but never takes a flag for one" do
    expect(parse("--from-github", "abc1234567", "--production").github_revision).to eq("abc1234567")
    expect(parse("--from-github=abc1234567").github_revision).to eq("abc1234567")
    config = parse("--from-github", "--production")
    expect(config.github_revision).to eq("HEAD")
    expect(config.staging).to be(false)
  end

  it "refuses to combine with --skip-build or --build-only" do
    expect { parse("--from-github", "--skip-build") }.to raise_error(Deploy::UsageError)
    expect { parse("--build-only", "--from-github") }.to raise_error(Deploy::UsageError)
  end

  # A dry run normally implies --skip-build, which would quietly replace the
  # GitHub checks with "the tags exist". --from-github builds nothing anyway,
  # so its dry run keeps asking GitHub what a real one would.
  it "keeps the GitHub checks in a dry run" do
    config = parse("--from-github", "--dry-run")

    expect(config.dry_run).to be(true)
    expect(config.skip_build).to be(false)
    expect(config.from_github).to be(true)
  end

  it "documents the flag and its waiting budget" do
    expect(described_class::USAGE).to include("--from-github [SHA]", "GITHUB_IMAGES_TIMEOUT")
  end

  it "keeps building locally by default" do
    expect(parse.from_github).to be(false)
    expect(parse.github_revision).to be_nil
    expect(parse("--build-locally").from_github).to be(false)
  end

  it "makes --from-github the default for HEAD when the operator flips SYRUS_DEPLOY_FROM_GITHUB" do
    env = { "SYRUS_DEPLOY_FROM_GITHUB" => "1" }

    config = parse("--production", env: env)
    expect(config.from_github).to be(true)
    expect(config.github_revision).to eq("HEAD")
    expect(parse("--from-github", "abc1234567", env: env).github_revision).to eq("abc1234567")
    expect(parse("--dry-run", env: env).from_github).to be(true)
    expect(parse(env: { "SYRUS_DEPLOY_FROM_GITHUB" => "0" }).from_github).to be(false)
  end

  it "keeps the local build as the fallback once GitHub is the default" do
    env = { "SYRUS_DEPLOY_FROM_GITHUB" => "1" }

    expect(parse("--build-locally", env: env).from_github).to be(false)
    expect(parse("--skip-build", env: env).from_github).to be(false)
    expect(parse("--build-only", env: env).from_github).to be(false)
    expect(described_class::USAGE).to include("--build-locally", "SYRUS_DEPLOY_FROM_GITHUB=1")
  end

  it "refuses --build-locally together with --from-github" do
    expect { parse("--build-locally", "--from-github") }.to raise_error(Deploy::UsageError)
  end
end

RSpec.describe Deploy::Runner, "image source" do
  it "takes the images from GitHub under --from-github and builds them locally otherwise" do
    github = Deploy::Runner.new(config: Deploy::Config.new(env: {}, from_github: true), reporter: DeploySpec.reporter)
    local = Deploy::Runner.new(config: Deploy::Config.new(env: {}), reporter: DeploySpec.reporter)

    commit = "a" * 40
    [ github, local ].each do |runner|
      # Stop at the first image-source operation, before any cluster access.
      checkout = DeploySpec::GitCheckout.new(commit)
      ok = Deploy::Shell::Result.new(argv: [], stdout: "", stderr: "", status: 0)
      failed = Deploy::Shell::Result.new(argv: [], stdout: "", stderr: "", status: 1)
      allow(runner.shell).to receive(:read) { |argv| argv.first == "git" ? checkout.read(argv) : failed }
      allow(runner.shell).to receive(:write).and_return(ok)
      allow(runner.shell).to receive(:stream_write).and_return(ok)
      allow(runner.shell).to receive(:docker_lib) { |function| function == "syrus_docker_build_image" ? failed : ok }

      expect(runner.call).to eq(1)
    end

    expect(github.shell).to have_received(:read).with(array_including("gh", "api", "repos/tkadauke/syrus/commits/#{commit}"), any_args)
    expect(github.shell).not_to have_received(:docker_lib).with("syrus_docker_build_image", any_args)
    expect(github.repo.revision).to eq("HEAD")
    expect(local.shell).to have_received(:docker_lib).with("syrus_docker_build_image", "app", any_args)
    expect(local.repo.revision).to be_nil
  end
end
