require "rails_helper"
require "tmpdir"

RSpec.describe Steps::PreflightGrader do
  let_it_be(:job) { Factories.job }
  let_it_be(:workflow) { Workflow.create!(job: job, trigger_kind: "main_branch_repair") }
  let_it_be(:step) do
    Step.create!(workflow: workflow, kind: "preflight_grader", position: 101, iteration: 1,
                 details: { "name" => "rspec", "command" => "bin/rspec" })
  end
  let_it_be(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: 1) }
  let(:handler) { described_class.new(run) }

  around do |example|
    Dir.mktmpdir("syrus-preflight-grader") do |dir|
      @ws_path = Pathname.new(dir)
      example.run
    end
  end

  before do
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, path: @ws_path))
  end

  def namespaced_files
    FileUtils.mkdir_p(@ws_path.join("storage"))
    ns = PreflightGraderPolicy.database_namespace(step)
    [ @ws_path.join("storage/test#{ns}.sqlite3"), @ws_path.join("storage/test_search#{ns}.sqlite3-wal") ].each { |f| File.write(f, "x") }
  end

  it "gives the grader command its own test database namespace" do
    GitRunner.new.run("init", chdir: @ws_path.to_s)
    allow(ProcessRunner).to receive(:new).and_call_original
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "grader")) do |env:, **|
      throw :grader_started, env
    end

    env = catch(:grader_started) { handler.call }

    expect(env["TEST_ENV_NUMBER"]).to eq("pf#{step.id}")
    expect(env["SYRUS_TEST_DB_NAMESPACE"]).to eq("pf#{step.id}")
    expect(env["SEARCH_DATABASE_PATH"]).to eq("")
  end

  it "removes its database files even when the grader fails" do
    files = namespaced_files
    other = @ws_path.join("storage/testpf999999.sqlite3").tap { |f| File.write(f, "x") }
    failing_workspace = prepared_step_workspace(workflow, path: @ws_path)
    allow(failing_workspace).to receive(:setup).and_raise(Steps::Base::StepFailed, "boom")
    allow(handler).to receive(:workspace).and_return(failing_workspace)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    expect(files.none?(&:exist?)).to be(true)
    expect(other).to exist
  end
end
