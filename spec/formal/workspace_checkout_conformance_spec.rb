require "rails_helper"

RSpec.describe "WorkspaceCheckout model conformance" do
  cases = FormalConformance.cases("workspace_checkout")

  def workspace_for(example)
    workflow = instance_double(Workflow, id: 17)
    allow(workflow).to receive(:artifact).with("merge_train_id")
      .and_return(example.fetch("expected_sha_present") ? 23 : nil)
    job = instance_double(Job, id: 9, user: nil)
    repository = instance_double(Repository, slug: "example/repo", remote_url: "https://example.invalid/repo.git")
    git = instance_double(GitRunner)
    workspace = WorkflowWorkspace.allocate
    workspace.instance_variable_set(:@workflow, workflow)
    workspace.instance_variable_set(:@job, job)
    workspace.instance_variable_set(:@repository, repository)
    workspace.instance_variable_set(:@git, git)
    workspace.instance_variable_set(:@path, instance_double(Pathname, exist?: example.fetch("workspace_exists"), to_s: "/tmp/workspace"))
    workspace.instance_variable_set(:@branch_name, "work")
    workspace.instance_variable_set(:@required_branch, example.fetch("required_branch") ? "integration" : nil)
    workspace.instance_variable_set(:@env, {})
    workspace
  end

  def reconstructed_source(workspace, example)
    if example.fetch("workspace_exists")
      allow(workspace).to receive_messages(
        refuse_exhausted_clone_checkout_recovery!: nil,
        recover_invalid_checkout_if_safe!: nil,
        ensure_exclude_entry: nil,
        ensure_clean_working_tree: nil,
        configure_git_author: nil,
        verify_required_branch!: nil
      )
      expect(workspace).not_to receive(:clone_and_checkout)
      workspace.send(:setup_locked)
      return "prior_workspace"
    end

    # Exercise the ordinary reconstruction stage independently. Required
    # branch enforcement is the following stage and is checked below against
    # the same fixture row.
    workspace.instance_variable_set(:@required_branch, nil)
    allow(workspace).to receive_messages(
      commit_sha_revision?: false,
      base_revision?: false,
      base_on_upstream_default?: false,
      checkpoint_ref: (example.fetch("checkpoint_exists") ? "refs/checkpoint" : nil),
      skip_existing_branch_checkout?: false,
      restore_durable_workflow_progress!: false,
      recover_unpublished_direct_branch_if_missing!: nil,
      checkout_main_sha!: nil
    )
    allow(workspace.instance_variable_get(:@job)).to receive_messages(main_grader?: false, deploy_job?: false, external_pr?: false)

    chosen = nil
    allow(workspace).to receive(:checkout_checkpoint_ref!) { chosen = "checkpoint" }
    allow(workspace).to receive(:ls_remote_ref_sha)
      .and_return(example.fetch("published_head_exists") ? ("a" * 40) : nil)
    allow(workspace).to receive(:authenticated_git) { |_operation, &block| block.call("authenticated-url") }
    allow(workspace).to receive(:fetch_via_transport!) { |**_options, &block| block.call }
    allow(workspace.instance_variable_get(:@git)).to receive(:run) do |*args, **_options|
      if args.first == "ls-remote"
        example.fetch("published_head_exists") ? ("a" * 40) + "\trefs/heads/work\n" : ""
      elsif args.first == "switch"
        chosen = "published_head"
      elsif args.first == "checkout" && args.include?("-b")
        chosen = "base"
      end
      ""
    end

    workspace.send(:finish_remote_clone_checkout!)
    chosen
  end

  def selected_source(workspace, example, reconstructed)
    return reconstructed unless example.fetch("required_branch")

    expected_sha = "e" * 40
    if example.fetch("expected_sha_present")
      allow(MergeTrain).to receive(:find_by).with(id: 23)
        .and_return(instance_double(MergeTrain, integration_sha: expected_sha))
    end
    allow(workspace).to receive_messages(
      git_operation_in_progress?: false,
      current_branch_name: (example.fetch("already_on_required") ? "integration" : "member"),
      head_sha: (example.fetch("required_tip_matches") ? expected_sha : ("s" * 40)),
      git_object_present?: example.fetch("expected_object_present")
    )
    allow(workspace).to receive(:local_branch_exists?).with("integration")
      .and_return(example.fetch("required_branch_available"))
    checkpoint = instance_double(RunCheckpoint, remote_ref: "refs/checkpoint")
    allow(workspace).to receive(:required_branch_checkpoint_for).with(expected_sha)
      .and_return(example.fetch("required_checkpoint_present") ? checkpoint : nil)
    allow(workspace).to receive(:authenticated_git) { |_operation, &block| block.call("authenticated-url") }

    fetched_checkpoint = false
    restored_tip = false
    allow(workspace.instance_variable_get(:@git)).to receive(:run) do |*args, **_options|
      fetched_checkpoint = true if args.first == "fetch"
      restored_tip = true if args.first == "checkout" && args.include?(expected_sha)
      restored_tip = true if args.first == "checkout" && args.include?("FETCH_HEAD")
      ""
    end

    workspace.send(:verify_required_branch!)
    if fetched_checkpoint
      "restored_checkpoint"
    elsif restored_tip
      "restored_local_object"
    elsif !example.fetch("expected_sha_present")
      "required_branch_only"
    else
      "required_tip"
    end
  rescue WorkflowWorkspace::RequiredBranchUnavailable
    "unavailable"
  end

  it "covers every combination of workspace and durable-source availability" do
    expect(cases.size).to eq(1024)
  end

  cases.each do |example|
    inputs = example.slice(
      "workspace_exists", "checkpoint_exists", "published_head_exists",
      "required_branch", "already_on_required", "required_branch_available",
      "expected_sha_present", "required_tip_matches", "expected_object_present",
      "required_checkpoint_present"
    )

    it "selects #{example.fetch('selected_source')} for #{inputs.inspect}" do
      workspace = workspace_for(example)
      reconstructed = reconstructed_source(workspace, example)

      expect(reconstructed).to eq(example.fetch("reconstructed_source"))
      expect(selected_source(workspace_for(example), example, reconstructed)).to eq(example.fetch("selected_source"))
    end
  end
end
