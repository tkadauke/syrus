require "rails_helper"

RSpec.describe ChatJobWorkStatus do
  it "batches stage and ordinary dependency checks and skips unresolved references" do
    user = Factories.user
    repository = Factories.repository(user:)
    stage = SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).and_call_original
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
    jobs = 3.times.map do |i|
      job = Factories.job_record(user:, repository:, issue_number: 10 + i, state: "queued")
      upstream = Factories.job_record(user:, repository:, issue_number: 20 + i, state: "closed", closure_reason: "cancelled")
      JobDependency.create!(job:, depends_on_job: upstream, source: "manual",
        satisfaction_mode: "deployment_stage", required_deployment_stage_name: "staging")
      JobDeploymentStageStatus.create!(job: upstream, stage_name: "staging", reached_at: Time.current) if i.zero?
      other = Factories.job_record(user:, repository:, issue_number: 30 + i, state: "running")
      JobDependency.create!(job:, depends_on_job: other, source: "manual")
      JobDependency.create!(job:, unresolved_owner: "example", unresolved_repo: "other", unresolved_number: 40 + i, source: "parsed")
      job
    end

    single, single_queries = states_and_queries(jobs.take(1))
    states, queries = states_and_queries(jobs)

    expect(single).to eq(%w[queued])
    expect(states).to eq(%w[queued dependency_failed dependency_failed])
    expect(queries.grep(/job_deployment_stage_statuses/).size).to be <= single_queries.grep(/job_deployment_stage_statuses/).size
    expect(queries.size).to be <= single_queries.size
  end

  def states_and_queries(jobs)
    queries = []
    capture = ->(event) { queries << event.payload[:sql] if event.payload[:sql].match?(/\ASELECT/i) && event.payload[:name] != "SCHEMA" }
    states = ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      statuses = described_class.new(jobs)
      jobs.map { |job| statuses.for(job, workflow: nil).fetch(:effective_state) }
    end
    [ states, queries ]
  end
end
