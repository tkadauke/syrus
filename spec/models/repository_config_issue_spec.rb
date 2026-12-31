require "rails_helper"

RSpec.describe RepositoryConfigIssue do
  let_it_be(:repository) { Factories.job.repository }
  let(:now) { Time.zone.parse("2026-12-24 12:00:00") }

  def passing(probe) = Probes::Result.new(probe: probe, status: :passed)
  def failing(probe) = Probes::Result.new(probe: probe, status: :failed, code: :base_branch_missing)

  describe ".open!" do
    it "opens one issue per kind, refreshing the one already open" do
      first = described_class.open!(repository, kind: "base_branch_missing", evidence: { branch: "main" }, now: now)
      again = described_class.open!(repository, kind: "base_branch_missing", evidence: { branch: "main" }, now: now + 1.hour)

      expect(again).to eq(first)
      expect(again.detected_at).to eq(now)
      expect(described_class.where(repository_id: repository.id).count).to eq(1)
    end

    it "reopens a cleared issue as a new detection" do
      issue = described_class.open!(repository, kind: "invalid_configuration", now: now)
      described_class.clear!(repository, kind: "invalid_configuration", now: now + 1.minute)

      reopened = described_class.open!(repository, kind: "invalid_configuration", now: now + 1.hour)

      expect(reopened).to eq(issue)
      expect(reopened).to have_attributes(state: "open", cleared_at: nil, detected_at: now + 1.hour, last_probed_at: nil)
    end

    it "refuses a kind it does not know" do
      expect { described_class.open!(repository, kind: "mystery") }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end

  describe ".open_from_problem!" do
    def problem(branch) = Problem[:base_branch_missing, evidence: { branch: branch, repository: repository.slug }]

    it "opens the issue when the missing branch is the repository's base branch" do
      described_class.open_from_problem!(repository, problem(repository.base_default_branch))

      expect(described_class.open_issues.where(repository_id: repository.id, kind: "base_branch_missing").count).to eq(1)
    end

    it "ignores a missing job branch and any other Problem" do
      described_class.open_from_problem!(repository, problem("syrus/issue-1"))
      described_class.open_from_problem!(repository, Problem[:worker_died])

      expect(described_class.where(repository_id: repository.id)).to be_empty
    end
  end

  describe ".observe_config!" do
    def loaded(outcome, note: nil) = RepoDefaultBranchSyrusYml::Result.new(config: nil, source: ".syrus.yml", note: note, outcome: outcome)

    it "opens an issue for an invalid file and clears it once the file parses or is gone" do
      described_class.observe_config!(repository, loaded(:invalid, note: "line 3"))
      expect(described_class.open_issues.find_by(repository_id: repository.id).evidence).to include("note" => "line 3")

      described_class.observe_config!(repository, loaded(:absent))
      expect(described_class.open_issues.where(repository_id: repository.id)).to be_empty
    end

    it "says nothing when the file could not be read" do
      described_class.open!(repository, kind: "invalid_configuration")

      described_class.observe_config!(repository, loaded(:unavailable))

      expect(described_class.open_issues.where(repository_id: repository.id).count).to eq(1)
    end
  end

  describe ".hold_schedule?" do
    before { described_class.open!(repository, kind: "base_branch_missing", evidence: { branch: "main" }, now: now) }

    it "holds the schedule while the issue's probe still fails" do
      allow(Probes::BaseBranchExists).to receive(:call).and_return(failing(:base_branch_exists))

      expect(described_class.hold_schedule?(repository, now: now)).to be(true)
    end

    it "clears the issue and releases the schedule when the probe passes" do
      allow(Probes::BaseBranchExists).to receive(:call).and_return(passing(:base_branch_exists))

      expect(described_class.hold_schedule?(repository, now: now)).to be(false)
      expect(described_class.find_by(repository_id: repository.id)).to have_attributes(state: "cleared", cleared_at: now)
    end

    it "keeps holding when the probe cannot find out" do
      allow(Probes::BaseBranchExists).to receive(:call).and_return(Probes::Result.new(probe: :base_branch_exists, status: :unavailable))

      expect(described_class.hold_schedule?(repository, now: now)).to be(true)
    end

    it "asks the probe at most once per interval" do
      allow(Probes::BaseBranchExists).to receive(:call).and_return(failing(:base_branch_exists))

      described_class.hold_schedule?(repository, now: now)
      described_class.hold_schedule?(repository, now: now + 1.minute)
      described_class.hold_schedule?(repository, now: now + described_class::PROBE_INTERVAL + 1.second)

      expect(Probes::BaseBranchExists).to have_received(:call).twice
    end

    it "does not hold a repository with no open issue" do
      other = Factories.job.repository

      expect(described_class.hold_schedule?(other, now: now)).to be(false)
    end
  end

  it "is the source of the repository page payload" do
    issue = described_class.open!(repository, kind: "base_branch_missing", evidence: { branch: "main" }, now: now)

    expect(issue.as_json_for_page).to include(kind: "base_branch_missing", state: "open", evidence: { "branch" => "main" })
  end
end
