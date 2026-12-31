require "rails_helper"

# Every non-reuse fixture drives WorkflowWorkspace's production validation and
# checkout control flow. Git transport is the boundary: the fake reports which
# refs exist and records the fetch/switch/checkout selected by the real method.
RSpec.describe "Workflow workspace checkout-source model conformance" do
  cases = FormalConformance.cases("workspace_checkout_source")
  SHA = "a" * 40

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def ruby_source(input)
    job = Factories.job_record(repository: repository, issue_number: SecureRandom.random_number(100_000) + 1)
    job.update!(branch_name: "syrus/formal-source", pr_number: 42) if input.fetch("published_required")
    workflow = Workflow.create!(job: job, trigger_kind: input.fetch("requirement") == "fresh" ? "initial" : "pr_comment")
    workflow.set_artifact!(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT, "syrus/integration") if input.fetch("required_declared")
    workflow.set_artifact!("checkpoint_ref", "refs/syrus/checkpoints/formal") if input.fetch("checkpoint_present")

    git = double("fixture git")
    commands = []
    allow(git).to receive(:run) do |*args, **|
      commands << args
      if args.first == "ls-remote"
        ref = args.last
        available = if ref == "refs/heads/syrus/integration"
          input.fetch("required_available")
        elsif ref == "refs/heads/syrus/formal-source"
          input.fetch("published_available")
        else
          ref == "refs/heads/#{repository.default_branch}"
        end
        available ? "#{SHA}\t#{ref}\n" : ""
      else
        ""
      end
    end
    workspace = WorkflowWorkspace.new(workflow, git: git)

    if input.fetch("workspace_present")
      allow(workspace).to receive(:path).and_return(instance_double(Pathname, exist?: true))
      %i[refuse_exhausted_clone_checkout_recovery! recover_invalid_checkout_if_safe!
        ensure_exclude_entry ensure_clean_working_tree configure_git_author verify_required_branch!].each do |method|
        allow(workspace).to receive(method)
      end
      workspace.send(:setup_locked)
      return "prior_workspace"
    end

    allow(workspace).to receive(:authenticated_git) { |_, &block| block.call("fixture-url") }
    allow(workspace).to receive(:fetch_via_transport!) { |**_, &block| block.call }
    allow(workspace).to receive(:checkout_main_sha!)
    allow(workspace).to receive(:recover_unpublished_direct_branch_if_missing!)

    recovery = instance_double(WorkflowWorkspaceRecovery, mutated?: input.fetch("prior_mutation"))
    point = input.fetch("durable_available") ?
      WorkflowWorkspaceRecovery::Candidate.new(ref: "refs/syrus/durable", sha: SHA,
        published_at: Time.current, id: 1, source: "checkpoint") : nil
    allow(recovery).to receive(:mutation_recovery_point).and_return(point)
    allow(WorkflowWorkspaceRecovery).to receive(:new).and_return(recovery)

    workspace.send(:validate_clone_checkout_branch!)
    required_cloned = input.fetch("required_declared") &&
      workspace.send(:clone_checkout_branch) == "syrus/integration"
    workspace.send(:finish_remote_clone_checkout!)

    return "checkpoint" if commands.any? { |args| args.first == "fetch" && args.include?("refs/syrus/checkpoints/formal") }
    return "durable_progress" if commands.any? { |args| args.first == "fetch" && args.include?("refs/syrus/durable") }
    return "required_branch" if required_cloned
    return "published_branch" if commands.any? do |args|
      args.first == "fetch" && args.any? { |arg| arg.to_s.include?("refs/heads/syrus/formal-source") }
    end
    return "base" if commands.any? { |args| args.first == "checkout" && args.include?("-b") }

    raise "real checkout path selected no modeled source: #{commands.inspect}"
  rescue WorkflowWorkspace::RequiredBranchUnavailable, WorkflowWorkspace::WorkflowProgressUnavailable
    "unavailable"
  end

  it "covers every modeled precedence and unavailable case" do
    by_requirement = cases.group_by { |row| row.fetch("requirement") }
    expect_input_coverage(by_requirement.fetch("fresh"), flags: %w[workspace_present])
    expect_input_coverage(by_requirement.fetch("follow_up"), flags: %w[published_available], published_required: [ true ])
    expect_input_coverage(by_requirement.fetch("checkpoint"), checkpoint_present: [ true ], durable_available: [ true ])
    expect_input_coverage(by_requirement.fetch("integration"), flags: %w[checkpoint_present required_available],
      required_declared: [ true ], published_available: [ true ])
    expect_input_coverage(by_requirement.fetch("recovery"), flags: %w[durable_available], prior_mutation: [ true ])
  end

  cases.each_with_index do |example, index|
    it "matches case #{index}: #{example.fetch('requirement')}" do
      expect(ruby_source(example)).to eq(example.fetch("source"))
    end
  end
end

RSpec.describe "Break-glass workspace checkout-source model conformance" do
  let(:user) { Factories.user }
  let(:job) { Factories.job_record(user:, repository: Factories.repository(user:)) }
  let(:failed) { Workflow.create!(job:, trigger_kind: "initial", state: "failed", last_workspace_hostname: "owner") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "break_glass_repair", artifacts: { "failed_workflow_id" => failed.id }) }

  def repair_mode(input, root)
    allow(WorkflowWorkspace).to receive(:data_root).and_return(root)
    allow(SyrusVersion).to receive(:hostname).and_return("owner")
    if input.fetch("local_tree")
      FileUtils.mkdir_p(WorkflowWorkspace.path_for(failed).join(".git", "info"))
      allow(FileUtils).to receive(:cp_r).and_raise(Errno::ENOSPC) unless input.fetch("snapshot_complete")
    end
    if input.fetch("blocked")
      if input.fetch("local_tree") && input.fetch("snapshot_complete")
        WorkflowWorkspace.path_for(failed).join(".git/info/exclude").make_symlink(root.join("outside"))
      else
        root.join("target").mkdir
      end
    end
    point = WorkflowWorkspaceRecovery::Candidate.new(ref: "refs/syrus/repair", sha: "a" * 40,
      published_at: Time.current, id: 1, source: "run_checkpoint")
    candidates = input.fetch("durable_available") ? [ point ] : []
    allow(WorkflowWorkspaceRecovery).to receive(:new).with(workflow: failed)
      .and_return(instance_double(WorkflowWorkspaceRecovery, durable_candidates: candidates))
    BreakGlass::Workspace.new(workflow, root.join("target")).prepare! do |path, ref|
      expect(ref).to eq(point.ref)
      FileUtils.mkdir_p(path.join(".git", "info"))
      input.fetch("durable_matches") ? point.sha : "b" * 40
    end
    workflow.artifact("break_glass_workspace").fetch("mode")
  rescue BreakGlass::Workspace::Unavailable
    "unavailable"
  end

  FormalConformance.cases("repair_workspace").each_with_index do |input, index|
    it "matches repair case #{index} (#{input.fetch('mode')})" do
      Dir.mktmpdir { |dir| expect(repair_mode(input, Pathname(dir))).to eq(input.fetch("mode")) }
    end
  end
end
