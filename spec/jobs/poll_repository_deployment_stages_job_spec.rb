require "rails_helper"

RSpec.describe PollRepositoryDeploymentStagesJob do
  let_it_be(:repository) { Factories.repository }
  let(:staging) { SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil) }
  let(:production) { SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "production", tag_pattern: nil) }
  let(:plan) { RepoDeploymentStagesReader::Result.new(stages: [ staging, production ], source: ".syrus.yml", note: nil) }

  before do
    allow(RepoDeploymentStagesReader).to receive(:for_repository).and_call_original
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(plan)
    [ staging, production ].each { |stage| stub_repository_content(repository, ref: stage.tag, files: {}) }
    allow_any_instance_of(FakeRepositoryContentProvider).to receive(:relation).and_return(:ahead)
  end

  def stages_for(job)
    JobDeploymentStageStatus.where(job: job).pluck(:stage_name)
  end

  it "records only missing stages for recently landed jobs" do
    missing_all = Factories.job_record(repository: repository, landed_sha: "sha1", state: "closed", issue_number: 100)
    missing_one = Factories.job_record(repository: repository, landed_sha: "sha2", state: "closed", issue_number: 101)
    obsolete_only = Factories.job_record(repository: repository, landed_sha: "sha4", state: "closed", issue_number: 104)
    complete = Factories.job_record(repository: repository, landed_sha: "sha3", state: "closed", issue_number: 102)
    stale = Factories.job_record(repository: repository, landed_sha: "sha5", state: "closed", issue_number: 105)
    unlanded = Factories.job_record(repository: repository, landed_sha: nil, state: "closed", issue_number: 103)
    stale.update_column(:finished_at, 30.days.ago)

    existing = JobDeploymentStageStatus.create!(job: missing_one, stage_name: "staging", reached_at: Time.current)
    JobDeploymentStageStatus.create!(job: obsolete_only, stage_name: "old_stage", reached_at: Time.current)
    JobDeploymentStageStatus.create!(job: complete, stage_name: "staging", reached_at: Time.current)
    JobDeploymentStageStatus.create!(job: complete, stage_name: "production", reached_at: Time.current)

    expect { described_class.perform_now(repository.id) }
      .not_to change { JobDeploymentStageStatus.where(job: complete).pluck(:id) }

    expect(stages_for(missing_all)).to contain_exactly("staging", "production")
    expect(stages_for(missing_one)).to contain_exactly("staging", "production")
    expect(existing.reload.tag_sha).to be_nil
    expect(stages_for(obsolete_only)).to contain_exactly("old_stage", "staging", "production")
    expect(stages_for(stale)).to be_empty
    expect(stages_for(unlanded)).to be_empty
  end

  it "caps each poll to a bounded number of landed jobs" do
    stub_const("#{described_class}::MAX_JOBS_PER_POLL", 2)
    complete = Factories.job_record(repository: repository, landed_sha: "complete", state: "closed", issue_number: 199)
    [ staging, production ].each do |stage|
      JobDeploymentStageStatus.create!(job: complete, stage_name: stage.name, reached_at: Time.current)
    end
    jobs = 3.times.map do |index|
      Factories.job_record(
        repository: repository,
        landed_sha: "sha#{index}",
        finished_at: (index + 1).minutes.ago,
        state: "closed",
        issue_number: 200 + index
      )
    end

    described_class.perform_now(repository.id)

    jobs.first(2).each { |job| expect(stages_for(job)).to contain_exactly("staging", "production") }
    expect(stages_for(jobs.last)).to be_empty
  end

  it "returns when deployment stages are not configured" do
    disabled = RepoDeploymentStagesReader::Result.new(stages: [], source: "none", note: "no deployment_stages configured")
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(disabled)

    job = Factories.job_record(repository: repository, landed_sha: "sha1", state: "closed")
    described_class.perform_now(repository.id)
    expect(stages_for(job)).to be_empty
  end

  it "defers detection when repository content is temporarily unavailable" do
    job = Factories.job_record(repository: repository, landed_sha: "sha1", state: "closed", issue_number: 300)
    stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("host unavailable"))
    allow(Rails.logger).to receive(:warn).and_call_original

    expect { described_class.perform_now(repository.id) }.not_to raise_error

    expect(stages_for(job)).to be_empty
    expect(Rails.logger).to have_received(:warn).with(a_string_including(repository.slug, RepositoryContent::Unavailable.name)).at_least(:once)
  end
end
