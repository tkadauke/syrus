require "rails_helper"

RSpec.describe MainBranchHealth::Tools::ReportMainConcernTool do
  include ActiveJob::TestHelper

  let_it_be(:run) do
    Factories.job.tap do |job|
      job.repository.update!(main_branch_health_enabled: true, main_branch_repair_enabled: true, main_branch_repair_blocks_work: true)
    end.initial_run
  end
  let(:repository) { run.job.repository }
  let(:sha) { "abc123" }

  before do
    AppSetting.current.update!(main_concern_report_threshold: 2)
    repository.update!(last_health_checked_sha: sha)
  end

  def call(reason: "Tests in files I did not touch are failing", failing_tests: nil)
    described_class.call(reason: reason, failing_tests: failing_tests, server_context: { run: run })
  end

  it "exposes the expected tool name and required schema" do
    expect(described_class.tool_name).to eq("report_main_concern")
    expect(described_class.input_schema_value.to_h[:required]).to eq(%w[reason])
  end

  it "creates a MainBranchHealth::ConcernReport with the provided reason" do
    expect { call }.to change { MainBranchHealth::ConcernReport.count }.by(1)

    report = MainBranchHealth::ConcernReport.last
    expect(report).to have_attributes(
      repository: repository,
      job: run.job,
      workflow: run.workflow,
      run: run,
      observed_sha: sha,
      reason: "Tests in files I did not touch are failing"
    )
  end

  it "stores failing_tests when provided" do
    call(failing_tests: [ "spec/foo_spec.rb", "spec/bar_spec.rb" ])

    expect(MainBranchHealth::ConcernReport.last.failing_tests).to eq([ "spec/foo_spec.rb", "spec/bar_spec.rb" ])
  end

  it "stores nil failing_tests when not provided" do
    call

    expect(MainBranchHealth::ConcernReport.last.failing_tests).to be_nil
  end

  it "returns a success response" do
    response = call
    expect(response).not_to be_error
    expect(response.content).to include(include(type: "text", text: a_string_matching(/\S/)))
    expect(MainBranchHealth::ConcernReport.where(run: run)).to be_present
  end

  it "rejects an empty reason" do
    response = call(reason: "  ")
    expect(response).to be_error
    expect(MainBranchHealth::ConcernReport.where(run: run)).to be_empty
  end

  it "writes a JobLog audit line" do
    expect { call }.to change { run.job_logs.where("chunk LIKE ?", "%[mcp] report_main_concern%").count }.by(1)
  end

  it "records a quorum for the reporting repository at its threshold" do
    AppSetting.current.update!(main_concern_report_threshold: 1)
    expect { call }.to change {
      MainBranchHealth::HealthCheck.where(repository: repository, sha: sha, source: "concern_quorum").count
    }.by(1)
  end

  it "normalizes binary-tagged UTF-8 in reason" do
    call(reason: "Tests failing in unrelated files".b)

    report = MainBranchHealth::ConcernReport.last
    expect(report.reason).to eq("Tests failing in unrelated files")
    expect(report.reason.encoding).to eq(Encoding::UTF_8)
  end

  it "rejects timeout-only latest grader failures as inconclusive" do
    run.workflow.set_artifact!("iterations", [
      [
        {
          "name" => "react-tests",
          "status" => "failed",
          "required" => true,
          "exit_code" => Steps::Grader::TIMEOUT_EXIT_CODE,
          "timed_out" => true,
          "output" => "Error: Test timed out in 5000ms."
        }
      ]
    ])

    response = call(reason: "React tests timed out on main", failing_tests: [ "react-tests" ])

    expect(response).to be_error
    expect(MainBranchHealth::ConcernReport.where(run: run)).to be_empty
  end

  it "accepts timeout-only latest grader failures when the repository opts in" do
    repository.update!(treat_grader_timeouts_as_failures: true)
    run.workflow.set_artifact!("iterations", [
      [
        {
          "name" => "react-tests",
          "status" => "failed",
          "required" => true,
          "exit_code" => Steps::Grader::TIMEOUT_EXIT_CODE,
          "timed_out" => true,
          "output" => "Error: Test timed out in 5000ms."
        }
      ]
    ])

    response = call(reason: "React tests timed out on main", failing_tests: [ "react-tests" ])

    expect(response).not_to be_error
    expect(MainBranchHealth::ConcernReport.last).to have_attributes(
      repository: repository,
      reason: "React tests timed out on main"
    )
  end

  it "accepts a run_id-only sidecar context" do
    expect {
      described_class.call(
        reason: "unrelated failures",
        server_context: { run_id: run.id }
      )
    }.to change { MainBranchHealth::ConcernReport.count }.by(1)
  end

  context "when aggregator reaches threshold" do
    it "triggers broken-main detection" do
      other_job = Factories.job(repository: repository)
      other_run = other_job.initial_run
      MainBranchHealth::ConcernReport.create!(
        repository: repository, job: other_job,
        workflow: other_run.workflow, run: other_run,
        observed_sha: sha,
        reason: "also failing"
      )

      expect {
        call
      }.to change { repository.reload.landing_paused }.to(true)
    end
  end
end
