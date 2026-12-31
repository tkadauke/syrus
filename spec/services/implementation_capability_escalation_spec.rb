require "rails_helper"

RSpec.describe ImplementationCapabilityEscalation do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }
  let_it_be(:workflow) { Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: job.agent_provider) }

  def graph_with_targets
    graph = TargetGraph.new
    graph.add_target(
      TargetGraph::Target.new(
        label: TargetGraph::Label.parse("//ios:grade/ui"),
        kind: "grader",
        project_id: "repo",
        source_scope: [ "ios/**/*" ],
        command: "xcodebuild test",
        capabilities: TargetGraph::ExecutionCapabilities.new(os: "macos")
      )
    )
    graph.add_target(
      TargetGraph::Target.new(
        label: TargetGraph::Label.parse("//backend:grade/specs"),
        kind: "grader",
        project_id: "repo",
        source_scope: [ "app/**/*" ],
        command: "bin/rspec",
        capabilities: TargetGraph::ExecutionCapabilities.new(os: "linux")
      )
    )
    graph
  end

  def add_linux_package_target(graph)
    graph.add_target(
      TargetGraph::Target.new(
        label: TargetGraph::Label.parse("//linux:grade/package"),
        kind: "grader",
        project_id: "repo",
        source_scope: [ "linux/**/*" ],
        command: "bin/linux-package",
        capabilities: TargetGraph::ExecutionCapabilities.new(os: "linux")
      )
    )
    graph
  end

  it "reports escalation when a Linux-planned implementation touches a Mac-only target" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "linux" ] },
      planned_execution_source: "defaulted"
    )

    result = described_class.call(
      workflow: workflow,
      graph: graph_with_targets,
      changed_files: [ "ios/App/View.swift" ]
    )

    expect(result).to be_escalated
    expect(result.required_capabilities).to eq("os" => [ "macos" ])
    expect(result.mismatches).to include(
      include("dimension" => "os", "planned" => [ "linux" ], "required" => [ "macos" ], "missing" => [ "macos" ])
    )
  end

  it "does not warn for mixed changes when the primary plan satisfies the most constrained target" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "inferred"
    )

    result = described_class.call(
      workflow: workflow,
      graph: graph_with_targets,
      changed_files: [ "ios/App/View.swift", "app/models/user.rb" ]
    )

    expect(result).not_to be_escalated
    expect(result.most_constrained_target.fetch("target_label")).to eq("//ios:grade/ui")
  end

  it "does not warn for mixed macOS and Linux changes when macOS is the primary placement" do
    workflow.update!(
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "inferred"
    )
    graph = add_linux_package_target(graph_with_targets)

    result = described_class.call(
      workflow: workflow,
      graph: graph,
      changed_files: [ "ios/App/View.swift", "linux/package.sh" ]
    )

    expect(result).not_to be_escalated
    expect(result.mismatched_targets).to be_empty
  end
end
