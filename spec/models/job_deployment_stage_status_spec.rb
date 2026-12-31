require "rails_helper"

RSpec.describe JobDeploymentStageStatus do
  it "belongs to a job and enforces one row per job/stage" do
    job = Factories.job_record(landed_sha: "abc123", state: "closed")
    described_class.create!(job: job, stage_name: "staging", reached_at: Time.current, tag_sha: "tagsha")

    duplicate = described_class.new(job: job, stage_name: "staging", reached_at: Time.current)

    expect(duplicate).not_to be_valid
    expect(duplicate.errors.where(:stage_name, :taken)).to be_present
  end

  it "rechecks dependent open Jobs waiting on the recorded deployment stage" do
    user = Factories.user
    repository = Factories.repository(user: user)
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - name: staging
          label: Staging
          tag: staging
        - name: production
          label: Production
          tag: production
    YAML

    upstream = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_merged")
    dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
    other_dependent = Factories.job_record(user: user, repository: repository, issue_number: 12, state: "queued")
    JobDependency.create!(
      job: dependent,
      depends_on_job: upstream,
      source: "manual",
      satisfaction_mode: "deployment_stage",
      required_deployment_stage_name: "staging"
    )
    JobDependency.create!(
      job: other_dependent,
      depends_on_job: upstream,
      source: "manual",
      satisfaction_mode: "deployment_stage",
      required_deployment_stage_name: "production"
    )

    staging = WorkUnits::Launcher.instantiate(kind: "initial", job: dependent)
    production = WorkUnits::Launcher.instantiate(kind: "initial", job: other_dependent)

    expect { described_class.create!(job: upstream, stage_name: "staging", reached_at: Time.current) }
      .to change { staging.first_step.runs.count }.from(0).to(1)
    expect(production.first_step.runs).to be_empty
  ensure
    RepoDeploymentStagesReader.clear_cache!(repository)
  end
end
