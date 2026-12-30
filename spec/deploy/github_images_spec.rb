# frozen_string_literal: true

require_relative "deploy_helper"
require_relative "../support/deploy_git"
require "stringio"

RSpec.describe Deploy::GithubImages do
  let(:commit) { "0123456789abcdef0123456789abcdef01234567" }
  let(:sha) { "0123456789" }
  let(:registries) do
    %w[ghcr.io/tkadauke/syrus ghcr.io/tkadauke/syrus-worker-dev ghcr.io/tkadauke/syrus-plugin-git-mirror]
  end
  let(:digests) { registries.each_with_index.to_h { |registry, i| [ registry, "sha256:#{i.to_s * 64}" ] } }
  let(:run_url) { "https://github.com/tkadauke/syrus/actions/runs/42" }

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:reporter) { Deploy::Reporter.new(out: out, err: err) }
  let(:clock) { Deploy::Clock::Fake.new }
  let(:config) { Deploy::Config.new(env: env, from_github: true) }
  let(:env) { {} }
  let(:repo) { Deploy::Repo.new(shell: DeploySpec::GitCheckout.new(commit), reporter:, revision: "HEAD") }
  let(:images) { Deploy::Images.new(config:, repo:, shell:, reporter:) }
  let(:shell) { DeploySpec::FakeGithubShell.new(commit: commit) }

  # GitHub and the registry, as gh and docker buildx imagetools answer for
  # them. Every command is recorded, which is how the examples prove nothing
  # was built or uploaded.
  class DeploySpec::FakeGithubShell
    attr_reader :calls, :downloaded_runs
    attr_accessor :runs, :manifest, :tags, :pushed_commit, :dry_run, :dispatch_error

    def initialize(commit:)
      @calls = []
      @listed_runs = []
      @downloaded_runs = []
      @runs = []
      @tags = {}
      @pushed_commit = commit
      @dry_run = false
      @dispatch_error = nil
    end

    def dry_run? = dry_run

    def read(argv, **)
      @calls << argv
      case argv
      in [ "gh", "api", %r{\Arepos/.+/commits/}, *]
        pushed_commit ? ok("#{pushed_commit}\n") : failed("HTTP 422: No commit found for SHA")
      in [ "gh", "run", "list", *]
        # Consumed one answer per poll, so an example can say "in progress,
        # in progress, done"; the last answer sticks.
        @listed_runs = Array(runs.length > 1 ? runs.shift : runs.first)
        ok(JSON.generate(@listed_runs))
      in [ "gh", "run", "download", id, *, "--dir", dir ]
        @downloaded_runs << @listed_runs.find { |run| run.fetch("databaseId").to_s == id }
        return failed("no artifact matches") if manifest.nil?

        File.write(File.join(dir, Deploy::GithubImages::MANIFEST_FILE), JSON.generate(manifest))
        ok("")
      in [ "docker", "buildx", "imagetools", "inspect", ref, *]
        digest = tags[ref]
        digest ? ok(JSON.generate("mediaType" => "application/vnd.oci.image.index.v1+json", "digest" => digest)) : failed("not found")
      end
    end

    def write(argv, **)
      record(argv)
      return failed(dispatch_error) if dispatch_error && argv.first(3) == %w[gh workflow run]

      ok("")
    end

    def stream_write(argv, **) = record(argv)
    def docker_lib(*args, **)
      record([ "docker_lib", *args ])
      return ok("plugins/git_mirror/container ghcr.io/tkadauke/syrus-plugin-git-mirror") if args.first == "syrus_plugin_images"

      ok("")
    end

    def commands = calls.map { |argv| argv.join(" ") }

    private

    def record(argv)
      @calls << argv
      ok("")
    end

    def ok(stdout) = Deploy::Shell::Result.new(argv: [], stdout: stdout, stderr: "", status: 0)
    def failed(stderr) = Deploy::Shell::Result.new(argv: [], stdout: "", stderr: stderr, status: 1)
  end

  def run_record(status:, conclusion: nil, id: 42, created_at: "2026-11-28T10:00:00Z")
    {
      "databaseId" => id, "displayTitle" => "Deploy images #{commit}", "status" => status,
      "conclusion" => conclusion, "url" => "https://github.com/tkadauke/syrus/actions/runs/#{id}",
      "createdAt" => created_at
    }
  end

  def built_manifest(images: digests)
    {
      "schema" => 1, "commit" => commit, "tag" => sha, "platform" => "linux/amd64",
      "images" => images.transform_values { |digest| { "digest" => digest } }
    }
  end

  def tag_everything!
    digests.each { |registry, digest| shell.tags["#{registry}:#{sha}"] = digest }
  end

  subject(:github_images) do
    described_class.new(config: config, repo: repo, shell: shell, reporter: reporter,
      waiter: Deploy::Waiter.new(clock: clock, reporter: reporter), images: images)
  end

  def no_image_built_or_pushed!
    built = shell.commands.grep(/\Adocker (buildx )?build\b|\Adocker push\b|syrus_docker_build_image|syrus_docker_buildx_image/)
    expect(built).to be_empty
  end

  describe "waiting for the GitHub build" do
    it "polls while the run is in progress, then takes the images once the run succeeded and they are tagged" do
      shell.runs = [
        [],
        [ run_record(status: "queued") ],
        [ run_record(status: "in_progress") ],
        [ run_record(status: "completed", conclusion: "success") ]
      ]
      shell.manifest = built_manifest
      tag_everything!

      github_images.ensure_available!

      expect(shell.downloaded_runs).not_to be_empty
      expect(shell.downloaded_runs).to all(include("databaseId" => 42, "status" => "completed", "conclusion" => "success")),
        "expected downloads only after GitHub reported success, got #{shell.downloaded_runs.inspect}"
      expect(clock.slept).not_to be_empty
      expect(out.string).to include("GitHub build: #{run_url}")
      expect(out.string).to include("#{digests.size} image digests for #{sha} match GitHub's build")
    end

    it "times out with the run's state, after the configured budget" do
      shell.runs = [ [ run_record(status: "in_progress") ] ]

      expect { github_images.ensure_available! }
        .to raise_error(Deploy::Failure) { |error|
          expect(error.message).to include(sha, "1h", run_url, "in progress")
        }
      expect(clock.now).to be >= 3600
      no_image_built_or_pushed!
    end

    it "honours GITHUB_IMAGES_TIMEOUT and says how to start a run when none ever appears" do
      env["GITHUB_IMAGES_TIMEOUT"] = "2m"
      shell.runs = [ [] ]

      expect { github_images.ensure_available! }
        .to raise_error(Deploy::Failure) { |error|
          expect(error.message).to include("2m", "gh workflow run deploy-images.yml --repo tkadauke/syrus --ref main -f sha=#{commit}")
        }
      expect(clock.now).to eq(120)
    end
  end

  # The workflow builds only on dispatch, so the deploy asks for the build it
  # needs -- once -- and never for one GitHub already has an answer for.
  describe "dispatching the build on demand" do
    let(:dispatch) { "gh workflow run deploy-images.yml --repo tkadauke/syrus --ref main -f sha=#{commit}" }

    def dispatches = shell.commands.grep(/\Agh workflow run\b/)

    it "dispatches a build for a commit with no run, then waits for that run" do
      shell.runs = [
        [],
        [], # GitHub lists a dispatched run a few seconds late
        [ run_record(status: "queued") ],
        [ run_record(status: "completed", conclusion: "success") ]
      ]
      shell.manifest = built_manifest
      tag_everything!

      github_images.ensure_available!

      expect(dispatches).to eq([ dispatch ])
      expect(out.string).to include("no GitHub build for #{commit} yet; dispatching deploy-images.yml")
      expect(out.string).to include("#{digests.size} image digests for #{sha} match GitHub's build")
      no_image_built_or_pushed!
    end

    it "dispatches only once, however long GitHub takes to list the run" do
      env["GITHUB_IMAGES_TIMEOUT"] = "2m"
      shell.runs = [ [] ]

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure)
      expect(clock.now).to eq(120)
      expect(dispatches).to eq([ dispatch ])
      expect(shell.commands.grep(/\Agh run list/).size).to be > 1
    end

    it "reuses a run that already succeeded without dispatching another" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "success") ] ]
      shell.manifest = built_manifest
      tag_everything!

      github_images.ensure_available!

      expect(dispatches).to be_empty
      expect(clock.slept).to be_empty
    end

    it "waits for a run already in progress without dispatching another" do
      shell.runs = [ [ run_record(status: "in_progress") ], [ run_record(status: "completed", conclusion: "success") ] ]
      shell.manifest = built_manifest
      tag_everything!

      github_images.ensure_available!

      expect(dispatches).to be_empty
    end

    it "does not retrigger a failed build, and says how to rerun it" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "failure") ] ]

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.detail).to include("gh run rerun 42 --repo tkadauke/syrus --failed")
        expect(error.detail).to include("never retriggers a failed build")
      }
      expect(dispatches).to be_empty
    end

    it "fails with gh's answer when the dispatch is refused" do
      shell.runs = [ [] ]
      shell.dispatch_error = "HTTP 403: Resource not accessible by personal access token"

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(dispatches).to include(dispatch)
        expect(error.detail).to include("HTTP 403", "actions: write")
      }
      expect(clock.slept).to be_empty
    end

    it "uses the newest run for the commit, so a re-dispatch supersedes an earlier failure" do
      shell.runs = [ [
        run_record(status: "completed", conclusion: "failure", id: 41, created_at: "2026-11-28T09:00:00Z"),
        run_record(status: "completed", conclusion: "success", id: 43, created_at: "2026-11-28T11:00:00Z"),
        run_record(status: "completed", conclusion: "success", id: 99).merge("displayTitle" => "Deploy images #{"f" * 40}")
      ] ]
      shell.manifest = built_manifest
      tag_everything!

      github_images.ensure_available!

      expect(shell.commands).to include(a_string_starting_with("gh run download 43 "))
    end
  end

  describe "a failed GitHub build" do
    it "stops at once with a link to the run" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "failure") ] ]

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.message).to include(sha, run_url)
        expect(error.detail).to include("gh run rerun 42")
      }
      expect(clock.slept).to be_empty
      no_image_built_or_pushed!
    end

    it "treats a cancelled run as a failure too" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "cancelled") ] ]

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.message).to include(run_url, "cancelled")
      }
      expect(clock.slept).to be_empty
    end
  end

  describe "a missing image" do
    it "fails when the run succeeded but a tag is not in the registry" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "success") ] ]
      shell.manifest = built_manifest
      tag_everything!
      shell.tags.delete("ghcr.io/tkadauke/syrus-worker-dev:#{sha}")

      expect { github_images.ensure_available! }
        .to raise_error(Deploy::Failure) { |error|
          expect(error.detail).to eq(run_url)
          expect(error.message).to include("ghcr.io/tkadauke/syrus-worker-dev:#{sha}")
        }
      expect(shell.commands.grep(/imagetools create/)).to be_empty
    end

    it "fails when the run left no image manifest" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "success") ] ]

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.detail).to eq("no artifact matches")
      }
      expect(shell.commands.grep(/imagetools create/)).to be_empty
    end

    it "fails when GitHub built a different image set than this checkout deploys" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "success") ] ]
      shell.manifest = built_manifest(images: digests.except("ghcr.io/tkadauke/syrus-plugin-git-mirror"))
      tag_everything!

      expect { github_images.ensure_available! }
        .to raise_error(Deploy::Failure) { |error|
          expect(error.detail).to eq(run_url)
          expect(error.message).to include("ghcr.io/tkadauke/syrus-plugin-git-mirror")
        }
      expect(shell.commands.grep(/imagetools create/)).to be_empty
    end

    it "refuses a commit that is not on GitHub, before waiting for anything" do
      shell.pushed_commit = nil

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.detail).to include("HTTP 422")
      }
      expect(shell.commands.grep(/gh run list/)).to be_empty
    end
  end

  describe "the pinned digest" do
    before do
      shell.runs = [ [ run_record(status: "completed", conclusion: "success") ] ]
      shell.manifest = built_manifest
      tag_everything!
    end

    it "is exactly the digest GitHub recorded, and :deployed (never the public :latest) is retagged to it without moving a layer" do
      github_images.ensure_available!

      registries.each do |registry|
        expect(shell.commands).to include("docker buildx imagetools inspect #{registry}:#{sha} --format {{json .Manifest}}")
        expect(shell.commands).to include("docker buildx imagetools create --tag #{registry}:deployed #{registry}@#{digests[registry]}")
      end
      expect(shell.commands.grep(/:latest/)).to be_empty
      no_image_built_or_pushed!
    end

    it "fails, before :deployed moves, when a tag no longer resolves to what GitHub built" do
      # Re-tagged after the run, by anyone: the bytes behind the tag are not
      # the ones GitHub built for this commit.
      shell.tags["ghcr.io/tkadauke/syrus:#{sha}"] = "sha256:#{"f" * 64}"

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.detail).to include("ghcr.io/tkadauke/syrus:#{sha}", "sha256:#{"f" * 64}", digests.fetch("ghcr.io/tkadauke/syrus"))
      }
      expect(shell.commands.grep(/imagetools create/)).to be_empty
    end

    it "fails when the manifest names another tag than this deploy pins" do
      shell.manifest = built_manifest.merge("tag" => "0123456")

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.detail).to eq(run_url)
        expect(error.message).to include("0123456", sha)
      }
      expect(shell.commands.grep(/imagetools create/)).to be_empty
    end
  end

  describe "a dry run" do
    before { shell.dry_run = true }

    it "asks once and does not wait for a build still in progress" do
      shell.runs = [ [ run_record(status: "in_progress") ] ]

      github_images.ensure_available!

      expect(clock.slept).to be_empty
      expect(err.string).to include("dry run: GitHub images for #{sha} are not ready")
    end

    it "records the dispatch a commit with no run would get, and does not wait" do
      shell.runs = [ [] ]

      github_images.ensure_available!

      expect(shell.commands).to include("gh workflow run deploy-images.yml --repo tkadauke/syrus --ref main -f sha=#{commit}")
      expect(clock.slept).to be_empty
      expect(err.string).to include("dry run: GitHub images for #{sha} are not ready")
    end

    it "still fails on a failed build, which no real deploy could get past either" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "failure") ] ]

      expect { github_images.ensure_available! }.to raise_error(Deploy::Failure) { |error|
        expect(error.detail).to include("gh run rerun 42")
      }
      expect(clock.slept).to be_empty
    end

    it "verifies and records the :deployed retags when the build is done" do
      shell.runs = [ [ run_record(status: "completed", conclusion: "success") ] ]
      shell.manifest = built_manifest
      tag_everything!

      github_images.ensure_available!

      retags = shell.calls.select { |args| args.first(5) == %w[docker buildx imagetools create --tag] }
      expect(retags.map { |args| args.drop(5) }).to match_array(
        digests.map { |registry, digest| [ "#{registry}:deployed", "#{registry}@#{digest}" ] }
      )
    end
  end
end
