require "rails_helper"

# A dropped destination silently disables runtime-based test grouping.
RSpec.describe Steps::GraderFanout, "runtime profile details" do
  it "carries the runtime profile destinations into the grader Step details" do
    job = Factories.job
    workflow = job.workflows.last
    loop_id = SecureRandom.uuid
    collect = workflow.steps.create!(kind: "grader_collect", position: 102, iteration: 1, loop_id: loop_id)
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 101, iteration: 1, loop_id: loop_id, next_step: collect)
    run = Factories.run(job: job, step: fanout, trigger_kind: workflow.trigger_kind, state: "running")
    handler = described_class.new(run)

    Dir.mktmpdir do |dir|
      path = Pathname.new(dir)
      path.join(".syrus.yml").write(<<~YAML)
        grade:
          - name: rspec-ci-2-of-4
            run: bin/rspec
            metadata:
              grader_framework: rspec
              runtime_profile_destination: .syrus/parallel_runtime_rspec-ci-2-of-4.log
              shard_runtime_profile_destination: .syrus/shard_runtime_rspec-ci.log
              shard_runtime_profile_key: rspec-ci
      YAML
      git = GitRunner.new
      git.run("init", "-q", chdir: dir)
      git.run("add", ".syrus.yml", chdir: dir)
      git.run("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "initial", chdir: dir)
      workspace = WorkflowWorkspace.new(workflow)
      allow(workspace).to receive_messages(setup: nil, path: path, base_ref: "HEAD")
      allow(handler).to receive(:workspace).and_return(workspace)

      handler.call
    end

    expect(workflow.steps.where(loop_id: loop_id, kind: "grader").sole.details).to include(
      "runtime_profile_destination" => ".syrus/parallel_runtime_rspec-ci-2-of-4.log",
      "shard_runtime_profile_destination" => ".syrus/shard_runtime_rspec-ci.log",
      "shard_runtime_profile_key" => "rspec-ci"
    )
  end
end
