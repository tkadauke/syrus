require "rails_helper"

RSpec.describe App::DeployAvailability do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repo) { Factories.repository(user: user) }

  # `.syrus.yml` is read through RepositoryContent (RepoDefaultBranchSyrusYml),
  # never the repository's local bare clone -- web pods don't mount the
  # worker's on-disk clones (see "Deploy target" in CLAUDE.md). The fake
  # content provider stands in for whichever provider plugin serves the repo.
  def stub_syrus_yml(content)
    stub_repository_content(repo, files: content ? { SyrusYml::CONFIG_FILE => content } : {})
  end

  describe ".configured?" do
    it "is true when .syrus.yml declares a deploy block" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")

      expect(described_class.configured?(repo)).to be(true)
    end

    it "is false when .syrus.yml has no deploy block" do
      stub_syrus_yml("preview:\n  start: bin/dev\n")

      expect(described_class.configured?(repo)).to be(false)
    end

    it "is false when there is no .syrus.yml on the default branch" do
      stub_syrus_yml(nil)

      expect(described_class.configured?(repo)).to be(false)
    end

    it "is false when .syrus.yml cannot be parsed" do
      stub_syrus_yml("deploy:\n  run:\n")

      expect(described_class.configured?(repo)).to be(false)
    end
  end

  describe ".allow_unapproved?" do
    it "is true when deploy.allow_unapproved is set" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n  allow_unapproved: true\n")

      expect(described_class.allow_unapproved?(repo)).to be(true)
    end

    it "defaults to false when deploy.allow_unapproved is not set" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")

      expect(described_class.allow_unapproved?(repo)).to be(false)
    end

    it "defaults to false when deploy is not configured at all" do
      stub_syrus_yml(nil)

      expect(described_class.allow_unapproved?(repo)).to be(false)
    end
  end

  describe ".planned_execution_requirements" do
    it "is nil when deploy.capabilities is not declared" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")

      expect(described_class.planned_execution_requirements(repo)).to be_nil
    end

    it "is nil when deploy is not configured" do
      stub_syrus_yml(nil)

      expect(described_class.planned_execution_requirements(repo)).to be_nil
    end

    it "returns the declared os placement" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n  capabilities:\n    os: macos\n")

      expect(described_class.planned_execution_requirements(repo)).to include(
        "capabilities" => include("os" => [ "macos" ]),
        "source" => "inferred"
      )
    end
  end

  it "falls back to the repository owner's credentials when no user is given" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  allow_unapproved: true\n")

    expect(described_class.allow_unapproved?(repo)).to be(true)
  end

  describe ".planned_execution_requirements" do
    it "carries a typed deploy's declared placement" do
      stub_syrus_yml("deploy:\n  type: zealot_ios\n  project: App/project.yml\n  scheme: App\n")

      expect(described_class.planned_execution_requirements(repo)).to include("capabilities" => { "os" => [ "macos" ] }, "source" => "inferred")
    end

    it "is nil for an untyped deploy, which keeps the Job's own placement" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")

      expect(described_class.planned_execution_requirements(repo)).to be_nil
    end

    it "is nil when deploy is not configured" do
      stub_syrus_yml(nil)

      expect(described_class.planned_execution_requirements(repo)).to be_nil
    end
  end
end
