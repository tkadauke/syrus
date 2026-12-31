require "rails_helper"

# The worker losing its own database connection is the worker failing, not
# the step. Production recorded it as a `timeout` -- read from an earlier
# no-capable-worker hold that quoted a "timed out" environment check -- and,
# with no such text, as a non-retryable application_error.
RSpec.describe RunFailureClassifier, "for a lost database connection" do
  let_it_be(:job) { Factories.job }
  let(:run) { job.initial_run }

  def classify!(error_class:, error_message:, agent_outcome: nil, logs: [], problem_evidence: nil)
    run.step.update!(kind: "format")
    run.update!(state: "failed", agent_outcome: agent_outcome)
    RunDiagnostic.create!(run: run, error_class: error_class, error_message: error_message, problem_evidence: problem_evidence)
    logs.each_with_index do |chunk, index|
      run.job_logs.create!(sequence: 900 + index, kind: "system", chunk: chunk)
    end
    described_class.classify(run.reload)
  end

  it "classifies a connection lost mid-query as a retryable lost worker, not a timeout from unrelated log text" do
    result = classify!(
      error_class: "ActiveRecord::ConnectionFailed",
      error_message: "Mysql2::Error::ConnectionError: Lost connection to MySQL server during query",
      logs: [
        "no live worker can satisfy Run queue requirements for runs-macos-arm64: {\"os\" => [\"macos\"]}; " \
          "worker environment checks failed: mac-mini: mysql_client (mysql2 build prerequisites failed: timed out)"
      ]
    )

    expect(result).to have_attributes(classification: "worker_died", retryable: true)
    expect(result.reason).to include("lost its database connection")
  end

  it "classifies a MySQL server gone away as a lost worker from the recorded vendor error number" do
    result = classify!(
      error_class: "ActiveRecord::StatementInvalid",
      error_message: "Mysql2::Error: MySQL server has gone away",
      problem_evidence: { "database_error_number" => 2006 }
    )

    expect(result).to have_attributes(classification: "worker_died", retryable: true)
  end

  it "does not read a lost connection out of the recorded message when no vendor number was recorded" do
    result = classify!(
      error_class: "ActiveRecord::StatementInvalid",
      error_message: "Mysql2::Error: MySQL server has gone away"
    )

    expect(result.classification).not_to eq("worker_died")
  end

  it "does not treat another recorded vendor error number as a lost connection" do
    result = classify!(
      error_class: "ActiveRecord::StatementInvalid",
      error_message: "Mysql2::Error: Lost connection to MySQL server",
      problem_evidence: { "database_error_number" => 1062 }
    )

    expect(result.classification).not_to eq("worker_died")
  end

  it "classifies an unreachable database as a lost worker when RunJob recorded the worker as lost" do
    result = classify!(
      error_class: "ActiveRecord::ConnectionNotEstablished",
      error_message: "Can't connect to server on 'syrus-mysql' (115)",
      agent_outcome: "worker_died"
    )

    expect(result).to have_attributes(classification: "worker_died", retryable: true)
  end

  it "keeps an unreachable database without that record as database contention" do
    result = classify!(
      error_class: "ActiveRecord::ConnectionNotEstablished",
      error_message: "Mysql2::Error: Too many connections"
    )

    expect(result.classification).to eq("database_lock")
  end

  it "does not read a lost connection out of step output" do
    result = classify!(
      error_class: "Steps::Base::StepFailed",
      error_message: "grader rspec failed (exit 1)",
      logs: [ "Mysql2::Error::ConnectionError: Lost connection to MySQL server during query" ]
    )

    expect(result.classification).not_to eq("worker_died")
  end
end
