require "rails_helper"

RSpec.describe Mcp::Tools::ProposeJobTool, :full_chat_access do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server_for(session)
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: session }
    )
  end

  def server
    server_for(chat_session)
  end

  def call_tool(arguments)
    arguments = arguments.deep_dup
    arguments[:planned_execution] = default_planned_execution unless arguments.key?(:planned_execution)
    call_tool_without_defaults(arguments)
  end

  def call_tool_without_defaults(arguments)
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "propose_job", arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def default_planned_execution
    { capabilities: { os: [ "linux" ] } }
  end

  def stub_deployment_stage(name = "staging")
    stage = SyrusYml::DeploymentStage.new(name: name, label: name.titleize, tag: name, tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  it "stores an explicit priority and defaults it to medium" do
    urgent_response = call_tool(
      repo: repository.slug,
      title: "Urgent fix",
      description: "Handle this first.",
      priority: "urgent"
    )
    default_response = call_tool(
      repo: repository.slug,
      title: "Normal fix",
      description: "Handle this normally."
    )

    expect(response_payload(urgent_response)).to include(priority: "urgent")
    expect(response_payload(urgent_response)).not_to have_key(:id)
    expect(ChatProposal.find_by!(slug: response_payload(urgent_response).fetch(:slug))).to have_attributes(priority: "urgent")
    expect(ChatProposal.find_by!(slug: response_payload(default_response).fetch(:slug))).to have_attributes(priority: "medium")
  end

  it "creates a delegated proposal in the owner chat with the execution chat as its response destination" do
    owner_chat = ChatSession.create!(user: user, repository: repository)
    chat_session.define_singleton_method(:owner_facing_chat_session) { owner_chat }

    response = call_tool(repo: repository.slug, title: "Delegated work", description: "Build it.")
    proposal = owner_chat.proposals.find_by!(slug: response_payload(response).fetch(:slug))

    expect(proposal.response_chat_session).to eq(chat_session)
    expect(chat_session.proposals).to be_empty
    expect(owner_chat.messages.where(proposal: proposal).count).to eq(1)
  end

  it "rejects an unknown priority before creating a proposal" do
    response = call_tool(
      repo: repository.slug,
      title: "Invalid priority",
      description: "Do not create this.",
      priority: "critical"
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include('"urgent", "high", "medium", "low"')
    expect(chat_session.proposals.find_by(title: "Invalid priority")).to be_nil
  end

  it "requires a reason for a question eagerness override and materializes both" do
    rejected = call_tool(repo: repository.slug, title: "Ask more", description: "Build it.", question_eagerness: "collaborative")
    expect(rejected[:result][:isError]).to be_truthy
    expect(rejected.dig(:result, :content, 0, :text)).to include("question_eagerness_reason is required")

    accepted = described_class.call(
      repo: repository.slug, title: "Ask thoughtfully", description: "Build it.",
      question_eagerness: "collaborative", question_eagerness_reason: "The operator requested design check-ins.",
      planned_execution: default_planned_execution, server_context: { chat_session: chat_session }
    )
    proposal = ChatProposal.find_by!(slug: JSON.parse(accepted.content.first.fetch(:text)).fetch("slug"))
    expect(proposal).to have_attributes(
      question_eagerness: "collaborative",
      question_eagerness_reason: "The operator requested design check-ins."
    )
  end

  it "stores deployment-stage requirements for existing Job dependencies" do
    stub_deployment_stage("staging")
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 44)

    response = call_tool(
      repo: repository.slug,
      title: "Ship after staging",
      description: "Wait for staging.",
      dependency_requirements: [
        { job_id: prerequisite.id, satisfaction_mode: "deployment_stage", required_deployment_stage_name: "staging" }
      ]
    )

    expect(response[:result][:isError]).to be_falsey
    proposal = ChatProposal.find_by!(slug: response_payload(response).fetch(:slug))
    expect(proposal.depends_on_job_ids).to eq([ prerequisite.id ])
    expect(proposal.dependency_requirements).to contain_exactly(
      include("job_id" => prerequisite.id, "satisfaction_mode" => "deployment_stage", "required_deployment_stage_name" => "staging")
    )
    expect(response_payload(response).fetch(:dependency_requirements).sole).to include(
      satisfaction_mode: "deployment_stage",
      required_deployment_stage_name: "staging"
    )
  end

  it "accepts an unfiled upstream in this chat even when another chat has the same slug" do
    other = ChatSession.create!(user: user, repository: repository)
    other.proposals.create!(slug: "upstream", title: "Collision", body: "Different card", kind: "epic")
    ChatProposal.create!(chat_session: chat_session, slug: "upstream", title: "Upstream", body: "Build it.", kind: "job", repository: repository)
    stub_deployment_stage("staging")

    response = call_tool(
      repo: repository.slug,
      title: "Wait for unresolved proposal",
      description: "Wait for staging.",
      dependency_requirements: [
        { proposal_slug: "upstream", satisfaction_mode: "deployment_stage", required_deployment_stage_name: "staging" }
      ]
    )

    expect(response[:result][:isError]).to be_falsey
    downstream = chat_session.proposals.find_by!(title: "Wait for unresolved proposal")
    expect(downstream.dependencies.sole).to eq(chat_session.proposals.find_by!(slug: "upstream"))
    expect(downstream.dependency_requirements.sole).to include("required_deployment_stage_name" => "staging")
    expect(JobDependency.count).to eq(0)
  end

  it "tells agents to use real newlines in Markdown descriptions" do
    schema = described_class.input_schema_value.to_h

    expect(described_class.description_value).to include("real newline characters")
    expect(described_class.description_value).to include("literal")
    expect(described_class.description_value).to include("`\\n`")
    expect(schema.fetch(:properties).fetch(:description).fetch(:description)).to include("real newline characters")
    expect(schema.fetch(:properties).fetch(:description).fetch(:description)).to include("literal")
    expect(schema.fetch(:properties).fetch(:description).fetch(:description)).to include("`\\n`")
  end

  it "tells agents to declare where work runs and that the text is never read" do
    schema = described_class.input_schema_value.to_h
    planned_execution_schema = schema.fetch(:properties).fetch(:planned_execution)

    expect(described_class.description_value).to include("reads the proposal text to guess this")
    expect(described_class.description_value).to include("including saying a platform is out of scope")
    expect(described_class.description_value).to include("planned_execution.capabilities is REQUIRED")
    expect(schema.fetch(:required)).not_to include("planned_execution")
    expect(planned_execution_schema).not_to have_key(:required)
    expect(planned_execution_schema.fetch(:description)).to include("{\"os\":[\"linux\"]}")
    expect(planned_execution_schema.fetch(:description)).to include("Optional explicit")
  end

  # Documented contract (config/syrus_docs/chat.md): the caller declares
  # placement before the card exists, and missing or empty capabilities are
  # rejected rather than inferred from the title and description. Inferring
  # them planned ordinary work for a macOS host no worker advertises, so the
  # Job could never start -- a phone-filed bug report matched "iphone" in a
  # User-Agent, and a Kotlin/JVM Job matched the sentence excluding iOS.
  it "rejects a proposal that declares no placement" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix mobile Safari layout",
      description: "This is ordinary web frontend work."
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix mobile Safari layout")).to be_nil
  end

  it "rejects a proposal that declares empty capabilities" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix empty capabilities",
      description: "This must name a real execution placement.",
      planned_execution: { capabilities: {} }
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix empty capabilities")).to be_nil
  end

  it "rejects a proposal that declares only a project label" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix project-only placement",
      description: "A project label is not enough to choose a worker.",
      planned_execution: { project_label: "iOS App" }
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix project-only placement")).to be_nil
  end

  it "rejects a proposal that declares only a target label" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix target-only placement",
      description: "A target label is not enough to choose a worker.",
      planned_execution: { target_label: "//ios:app" }
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix target-only placement")).to be_nil
  end

  it "rejects a proposal that declares only a planned execution source" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix source-only placement",
      description: "A source is not enough to choose a worker.",
      planned_execution: { source: "operator" }
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix source-only placement")).to be_nil
  end

  it "rejects a proposal that declares parser-shaped placement keys without capabilities" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix parser-key-only placement",
      description: "Parser-shaped labels still need capabilities.",
      planned_execution: { planned_execution_project_label: "iOS App" }
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix parser-key-only placement")).to be_nil
  end

  it "rejects a proposal that declares an empty os capability" do
    response = call_tool_without_defaults(
      repo: repository.slug,
      title: "Fix empty os placement",
      description: "An empty os list is not enough to choose a worker.",
      planned_execution: { capabilities: { os: [] } }
    )

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
    expect(chat_session.proposals.find_by(title: "Fix empty os placement")).to be_nil
  end

  it "rejects a proposal that declares blank-only os capability values" do
    [
      [ "Fix blank os array placement", { os: [ "" ] } ],
      [ "Fix blank os string placement", { os: " " } ]
    ].each do |title, capabilities|
      response = call_tool_without_defaults(
        repo: repository.slug,
        title: title,
        description: "Blank os values are not enough to choose a worker.",
        planned_execution: { capabilities: capabilities }
      )

      expect(response[:result][:isError]).to be_truthy
      expect(response.dig(:result, :content, 0, :text)).to include("planned_execution.capabilities is required")
      expect(chat_session.proposals.find_by(title: title)).to be_nil
    end
  end

  it "rejects every forbidden capability key with actionable guidance before creating a proposal" do
    %i[runtime feature].each do |forbidden_key|
      response = call_tool_without_defaults(
        repo: repository.slug,
        title: "Reject #{forbidden_key}",
        description: "Dependencies are installed during preparation.",
        planned_execution: { capabilities: { os: [ "linux" ], forbidden_key => [ "node", "ruby" ] } }
      )

      expect(response[:result][:isError]).to be_truthy
      expect(response.dig(:result, :content, 0, :text)).to match(/forbidden keys: #{forbidden_key}.*Only os is permitted.*Ruby, Node, Chromium, Xcode, architecture, toolchains, and simulators/)
      expect(chat_session.proposals.find_by(title: "Reject #{forbidden_key}")).to be_nil
    end
  end

  it "normalizes literal backslash-n sequences in the description into real line breaks" do
    response = call_tool(
      repo: repository.slug,
      title: "Fix footer",
      description: "Steps:\\n1. Update copy\\n2. Ship it"
    )

    proposal = chat_session.proposals.find_by!(title: "Fix footer")
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.body).to eq("Steps:\n1. Update copy\n2. Ship it")
  end

  it "normalizes over-escaped quotes in the description into plain quotes" do
    response = call_tool(
      repo: repository.slug,
      title: "Fix tooltip copy",
      description: "The tooltip should read \\\"Saved successfully\\\" and use \\'smart\\' phrasing."
    )

    proposal = chat_session.proposals.find_by!(title: "Fix tooltip copy")
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.body).to eq("The tooltip should read \"Saved successfully\" and use 'smart' phrasing.")
  end

  it "creates a Job proposal targeting an existing Epic" do
    epic = Factories.epic(user: user, repository: repository, title: "Forum renovation")

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Install carved labels",
      description: "Every marble drawer deserves a label."
    )

    proposal = chat_session.proposals.find_by!(title: "Install carved labels")
    expect(response[:result][:isError]).to be_falsey
    expect(response_payload(response)).to include(slug: proposal.slug, kind: "job")
    expect(response_payload(response)).not_to have_key(:id)
    expect(response_payload(response)[:target_epic]).to include(id: epic.id, label: epic.slug)
    expect(proposal).to have_attributes(
      kind: "job",
      repository: repository,
      target_epic: epic
    )
    expect(chat_session.messages.last).to have_attributes(role: "assistant", proposal: proposal)
  end

  it "rejects Job proposals for read-tier repository collaborators" do
    repository
    collaborator = Factories.user(email_address: "proposal-reader@example.com", admin: false)
    repository.repository_memberships.create!(user: collaborator, role: "read")
    collaborator_chat = ChatSession.create!(user: collaborator, repository: repository)
    collaborator_server = server_for(collaborator_chat)

    raw = collaborator_server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: {
        name: "propose_job",
        arguments: {
          repo: repository.slug,
          title: "Read-only proposal",
          description: "This should not create a proposal.",
          planned_execution: default_planned_execution
        }
      }
    }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response[:result][:isError]).to be_truthy
    expect(response.dig(:result, :content, 0, :text)).to include("write access")
    expect(collaborator_chat.proposals.find_by(title: "Read-only proposal")).to be_nil
  end

  it "creates Job proposals for team-granted write collaborators" do
    repository
    collaborator = Factories.user(email_address: "proposal-team-writer@example.com", admin: false)
    team = Team.create!(name: "Proposal Writers")
    team.team_memberships.create!(user: collaborator, role: "member")
    team.team_repositories.create!(repository: repository, role: "write")
    collaborator_chat = ChatSession.create!(user: collaborator, repository: repository)
    collaborator_server = server_for(collaborator_chat)

    raw = collaborator_server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: {
        name: "propose_job",
        arguments: {
          repo: repository.slug,
          title: "Team proposal",
          description: "This should create a proposal.",
          planned_execution: default_planned_execution
        }
      }
    }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response[:result][:isError]).to be_falsey
    proposal = collaborator_chat.proposals.find_by!(title: "Team proposal")
    expect(proposal.repository).to eq(repository)
  end

  it "creates and files Job proposals for direct write collaborators" do
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 82)
    collaborator = Factories.user(email_address: "proposal-direct-writer@example.com", admin: false)
    repository.repository_memberships.create!(user: collaborator, role: "write")
    collaborator_chat = ChatSession.create!(user: collaborator, repository: repository)
    collaborator_server = server_for(collaborator_chat)

    raw = collaborator_server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: {
        name: "propose_job",
        arguments: {
          repo: repository.slug,
          title: "Direct membership proposal",
          description: "This should create and file a proposal.",
          depends_on_job_ids: [ prerequisite.id ],
          planned_execution: default_planned_execution
        }
      }
    }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response[:result][:isError]).to be_falsey
    proposal = collaborator_chat.proposals.find_by!(title: "Direct membership proposal")
    expect(proposal.depends_on_job_ids).to eq([ prerequisite.id ])
    result = ChatProposalFiler.new(user: collaborator, repository: repository).file!([ proposal ])

    expect(result.jobs.sole).to have_attributes(user: collaborator, repository: repository)
    expect(result.jobs.sole.dependencies.sole.depends_on_job).to eq(prerequisite)
  end

  it "stores an explicit planned execution override on the proposal and filed Job" do
    response = call_tool(
      repo: repository.slug,
      title: "Fix Xcode project",
      description: "Repair the iOS app build.",
      planned_execution: {
        project_label: "iOS App",
        target_label: "//ios:app",
        capabilities: { os: [ "macos" ] }
      }
    )

    proposal = chat_session.proposals.find_by!(title: "Fix Xcode project")
    payload = response_payload(response)
    expect(response[:result][:isError]).to be_falsey
    expect(payload[:planned_execution]).to include(
      source: "operator",
      capabilities: { os: [ "macos" ] }
    )

    result = ChatProposalFiler.new(user: user, repository: repository).file!([ proposal ])
    expect(result.jobs.sole.planned_execution_json).to include(
      "project_label" => "iOS App",
      "target_label" => "//ios:app",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "operator"
    )
  end

  it "rejects malformed explicit planned execution capabilities" do
    response = call_tool(
      repo: repository.slug,
      title: "Fix Xcode project",
      description: "Repair the iOS app build.",
      planned_execution: {
        capabilities: "macos"
      }
    )

    expect(response[:result][:isError]).to eq(true)
    expect(response.fetch(:result).fetch(:content).first.fetch(:text)).to include("Invalid arguments")
    expect(chat_session.proposals.find_by(title: "Fix Xcode project")).to be_nil
  end

  it "does not attach active goal provenance by default" do
    ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Draft traceable work"
    )

    response = call_tool(
      repo: repository.slug,
      title: "Unrelated follow-up",
      description: "Do not stamp this proposal."
    )

    proposal = chat_session.proposals.find_by!(title: "Unrelated follow-up")
    payload = response_payload(response)
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.chat_goal).to be_nil
    expect(payload[:goal_provenance]).to be_nil
  end

  it "returns active goal provenance when requested for direct Job proposals" do
    goal = ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Draft traceable work"
    )

    response = call_tool(
      repo: repository.slug,
      title: "Trace provenance",
      description: "Stamp this proposal.",
      for_active_goal: true
    )

    proposal = chat_session.proposals.find_by!(title: "Trace provenance")
    payload = response_payload(response)
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.chat_goal).to eq(goal)
    expect(payload[:goal_provenance]).to include(
      chat_goal_id: goal.id,
      prompt_snapshot: include(prompt: "Draft traceable work")
    )
  end

  it "rejects active goal provenance when no goal is active" do
    response = call_tool(
      repo: repository.slug,
      title: "Trace provenance",
      description: "Stamp this proposal.",
      for_active_goal: true
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("requires an active Chat Goal")
    expect(chat_session.proposals.find_by(title: "Trace provenance")).to be_nil
  end

  it "rejects a Job proposed into a non-empty existing Epic without chaining onto its Jobs" do
    epic = Factories.epic(user: user, repository: repository, title: "Forum renovation")
    existing_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 9)

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Install carved labels",
      description: "Every marble drawer deserves a label."
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("already has Jobs")
    expect(response[:result][:content].first[:text]).to include("depends_on_job_ids")
    expect(chat_session.proposals.find_by(title: "Install carved labels")).to be_nil
  end

  it "accepts a Job proposed into a non-empty existing Epic when it chains onto an existing Job" do
    epic = Factories.epic(user: user, repository: repository, title: "Forum renovation")
    existing_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 9)

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Install carved labels",
      description: "Every marble drawer deserves a label.",
      depends_on_job_ids: [ existing_job.id ]
    )

    expect(response[:result][:isError]).to be_falsey
    proposal = chat_session.proposals.find_by!(title: "Install carved labels")
    expect(proposal.depends_on_job_ids).to eq([ existing_job.id ])
  end

  it "rejects a fork: chaining onto an Epic Job that already has a downstream child" do
    epic = Factories.epic(user: user, repository: repository, title: "Forum renovation")
    root_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 9)
    tail_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 10)
    JobDependency.create!(job: tail_job, depends_on_job: root_job, source: "manual", created_by_user: user)

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Second label carver",
      description: "Also chains onto the root, forking the stack.",
      depends_on_job_ids: [ root_job.id ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("single chain")
    expect(chat_session.proposals.find_by(title: "Second label carver")).to be_nil
  end

  it "rejects a merge: chaining onto more than one existing Epic Job at once" do
    epic = Factories.epic(user: user, repository: repository, title: "Forum renovation")
    first_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 9)
    second_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 10)

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Joint dedication",
      description: "Depends on both unrelated existing Jobs at once.",
      depends_on_job_ids: [ first_job.id, second_job.id ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("single chain")
    expect(chat_session.proposals.find_by(title: "Joint dedication")).to be_nil
  end

  it "creates an epicless Job proposal with dependency edges" do
    root = chat_session.proposals.create!(
      repository: repository,
      slug: "root",
      title: "Root",
      body: "Start here.",
      kind: "job"
    )

    response = call_tool(
      repo: repository.name,
      title: "Follow-up edict",
      description: "Continue in an orderly fashion.",
      depends_on: [ "root" ]
    )

    proposal = chat_session.proposals.find_by!(title: "Follow-up edict")
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.target_epic).to be_nil
    expect(proposal.dependencies).to contain_exactly(root)
    expect(proposal.dependency_requirements.sole).to eq("proposal_slug" => "root", "satisfaction_mode" => "success")
  end

  it "rejects depends_on slugs that do not reference Job proposals" do
    epic_proposal = chat_session.proposals.create!(
      repository: repository,
      slug: "epic-plan",
      title: "Epic plan",
      body: "Do this first.",
      kind: "epic"
    )

    response = call_tool(
      repo: repository.name,
      title: "Follow-up edict",
      description: "Continue in an orderly fashion.",
      depends_on: [ epic_proposal.slug ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("depends_on slug must reference a Job proposal")
    expect(chat_session.proposals.find_by(title: "Follow-up edict")).to be_nil
  end

  it "persists existing Epic dependencies" do
    prerequisite = Factories.epic(user: user, repository: repository)

    response = call_tool(
      repo: repository.slug,
      title: "Wait for the Epic",
      description: "Do this after the wider effort lands.",
      depends_on_epic_ids: [ prerequisite.id ]
    )

    proposal = chat_session.proposals.find_by!(title: "Wait for the Epic")
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.depends_on_epic_ids).to eq([ prerequisite.id ])
  end

  it "persists existing Job dependencies and returns them in the proposal payload" do
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)

    response = call_tool(
      repo: repository.slug,
      title: "Wait for the Job",
      description: "Do this after the prerequisite Job lands.",
      depends_on_job_ids: [ prerequisite.id ]
    )

    proposal = chat_session.proposals.find_by!(title: "Wait for the Job")
    payload = response_payload(response)
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.depends_on_job_ids).to eq([ prerequisite.id ])
    expect(payload[:depends_on_job_ids]).to eq([ prerequisite.id ])
  end

  it "rejects existing Job dependencies that are already closed unsuccessfully" do
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
    prerequisite.update_columns(state: "closed", closure_reason: "cancelled", finished_at: Time.current)

    response = call_tool(
      repo: repository.slug,
      title: "Wait forever",
      description: "This dependency cannot become satisfied.",
      depends_on_job_ids: [ prerequisite.id ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include(
      "Cannot depend on #{prerequisite.slug} because it is closed as cancelled and will not satisfy dependencies."
    )
    expect(chat_session.proposals.find_by(title: "Wait forever")).to be_nil
  end

  it "rejects proposal slugs that already materialized to closed unsuccessful Jobs" do
    prerequisite = chat_session.proposals.create!(
      repository: repository,
      slug: "failed-job",
      title: "Failed job",
      body: "Already failed.",
      kind: "job",
      job: Factories.job_record(user: user, repository: repository, issue_number: 7, state: "closed", closure_reason: "cancelled")
    )

    response = call_tool(
      repo: repository.slug,
      title: "Follow failed job",
      description: "This dependency cannot become satisfied.",
      depends_on: [ prerequisite.slug ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include(
      "Cannot depend on #{prerequisite.job.slug} because it is closed as cancelled and will not satisfy dependencies."
    )
    expect(chat_session.proposals.find_by(title: "Follow failed job")).to be_nil
  end

  it "rejects unknown Epic dependency IDs" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user)
    foreign_epic = Factories.epic(user: other_user, repository: other_repo)

    response = call_tool(
      repo: repository.slug,
      title: "Wrong owner",
      description: "This should not pass.",
      depends_on_epic_ids: [ foreign_epic.id, 123_456 ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("unknown depends_on_epic_ids")
    expect(chat_session.proposals.find_by(title: "Wrong owner")).to be_nil
  end

  it "rejects unknown Job dependency IDs" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user)
    foreign_job = Factories.job_record(user: other_user, repository: other_repo)

    response = call_tool(
      repo: repository.slug,
      title: "Wrong upstream",
      description: "This should not pass.",
      depends_on_job_ids: [ foreign_job.id, 123_456 ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("unknown depends_on_job_ids")
    expect(chat_session.proposals.find_by(title: "Wrong upstream")).to be_nil
  end

  it "rejects an Epic from another repository" do
    other_repo = Factories.repository(user: user, owner: "acme", name: "scrolls")
    epic = Factories.epic(user: user, repository: other_repo)

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Misfile the edict",
      description: "This should not pass."
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("epic_id was not found")
    expect(chat_session.proposals.find_by(title: "Misfile the edict")).to be_nil
  end

  it "rejects a done Epic and creates no proposal" do
    epic = Factories.epic(user: user, repository: repository, state: "done")

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Propose into done Epic",
      description: "This should not pass."
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("Epic #{epic.id} is done")
    expect(response[:result][:content].first[:text]).to include("cannot propose a Job into a closed Epic")
    expect(chat_session.proposals.find_by(title: "Propose into done Epic")).to be_nil
  end

  it "rejects an archived Epic and creates no proposal" do
    epic = Factories.epic(user: user, repository: repository, state: "archived")

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Propose into archived Epic",
      description: "This should not pass."
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("Epic #{epic.id} is archived")
    expect(response[:result][:content].first[:text]).to include("cannot propose a Job into a closed Epic")
    expect(chat_session.proposals.find_by(title: "Propose into archived Epic")).to be_nil
  end

  it "accepts an in_progress Epic and creates the proposal" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")

    response = call_tool(
      repo: repository.slug,
      epic_id: epic.id,
      title: "Propose into in_progress Epic",
      description: "This should succeed."
    )

    expect(response[:result][:isError]).to be_falsey
    proposal = chat_session.proposals.find_by!(title: "Propose into in_progress Epic")
    expect(proposal.target_epic).to eq(epic)
  end

  it "stores media_ids on the proposal when media is provided" do
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat_session,
      name: "Board snapshot",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )

    response = call_tool(
      repo: repository.slug,
      title: "Media job",
      description: "Attach the whiteboard.",
      media: [ "snapshot:#{snapshot.id}" ]
    )

    proposal = chat_session.proposals.find_by!(title: "Media job")
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.media_ids).to eq([ "snapshot:#{snapshot.id}" ])
  end

  it "stores backlog routing and returns it in the proposal payload" do
    response = call_tool(
      repo: repository.slug,
      title: "Hold this Job",
      description: "Create it later.",
      route_to_backlog: true
    )

    expect(response[:result]).to be_present
    proposal = chat_session.proposals.find_by!(title: "Hold this Job")
    payload = response_payload(response)
    expect(proposal.route_to_backlog).to be(true)
    expect(payload[:route_to_backlog]).to be(true)
    expect(payload[:initial_job_state]).to eq("backlog")
  end

  it "stores investigation intent and returns it in the proposal payload" do
    response = call_tool(
      repo: repository.slug,
      title: "Check on the flaky deploy job",
      description: "Look into why deploys keep failing and report back.",
      investigation: true
    )

    expect(response[:result]).to be_present
    proposal = chat_session.proposals.find_by!(title: "Check on the flaky deploy job")
    payload = response_payload(response)
    expect(proposal.investigation).to be(true)
    expect(payload[:investigation]).to be(true)
  end

  it "rejects an investigation proposal that targets an Epic" do
    epic = Factories.epic(user: user, repository: repository)

    response = call_tool(
      repo: repository.slug,
      title: "Investigate inside the Epic",
      description: "Look into it.",
      epic_id: epic.id,
      investigation: true
    )

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include(Job::INVESTIGATION_EPIC_ERROR)
    expect(chat_session.proposals.find_by(title: "Investigate inside the Epic")).to be_nil
  end

  it "defaults investigation to false" do
    response = call_tool(
      repo: repository.slug,
      title: "Normal implementation job",
      description: "Ship the fix."
    )

    proposal = chat_session.proposals.find_by!(title: "Normal implementation job")
    payload = response_payload(response)
    expect(proposal.investigation).to be(false)
    expect(payload[:investigation]).to be(false)
  end

  it "stores an empty media_ids array when media is omitted" do
    response = call_tool(
      repo: repository.slug,
      title: "No media job",
      description: "Nothing to attach."
    )

    proposal = chat_session.proposals.find_by!(title: "No media job")
    expect(response[:result][:isError]).to be_falsey
    expect(proposal.media_ids).to eq([])
  end

  it "returns an error for invalid media format" do
    response = call_tool(
      repo: repository.slug,
      title: "Bad media job",
      description: "Invalid reference.",
      media: [ "invalid-format" ]
    )

    expect(response[:result][:isError]).to be(true)
    expect(response[:result][:content].first[:text]).to include("invalid entry")
    expect(chat_session.proposals.find_by(title: "Bad media job")).to be_nil
  end

  it "broadcasts an update_proposal event after creating the proposal" do
    allow(AppEvents).to receive(:broadcast)

    call_tool(repo: repository.slug, title: "Broadcast test", description: "Check broadcast.")

    proposal = chat_session.proposals.find_by!(title: "Broadcast test")
    expect(AppEvents).to have_received(:broadcast).with(
      user: user,
      type: "updated",
      resource: "chat",
      id: chat_session.id,
      changed: [ "proposal" ],
      payload: hash_including(
        action: "update_proposal",
        proposal_id: proposal.id,
        job_status_proposal: hash_including(id: proposal.id, title: "Broadcast test", state: "proposed")
      )
    )
  end

  describe "tool schema descriptions" do
    let(:schema) { described_class.input_schema.instance_variable_get(:@schema) }
    let(:tool_description) { described_class.description }

    it "explains the Epic chain requirement when epic_id targets a non-empty Epic" do
      expect(tool_description).to match(/one stacked branch, not parallel branches/)
      expect(tool_description).to include("propose_epic_with_jobs")
      expect(tool_description).not_to include("`id` in the response")
      expect(tool_description).to include("future Job ID is assigned only when the operator confirms")

      depends_on_job_ids_desc = schema.fetch(:properties).fetch(:depends_on_job_ids).fetch(:description)
      expect(depends_on_job_ids_desc).to include("non-empty Epic")
    end

    it "aligns investigation guidance with Epic child Job constraints" do
      investigation_desc = schema.fetch(:properties).fetch(:investigation).fetch(:description)

      expect(tool_description).to include("Use\nthis standalone investigation path instead of placing spike, audit-only,\ndiscovery-only, or investigation-style child Jobs inside an Epic")
      expect(tool_description).to include("Epic\nchild Jobs should be reviewable, landable implementation work")
      expect(investigation_desc).to include("standalone read-only investigation Job")
      expect(investigation_desc).to include("exploratory spike, audit-only, discovery-only, or investigation-style work")
      expect(investigation_desc).to include("rather than placing that work inside an Epic")
    end
  end

  describe "provider override" do
    it "defaults to the default provider setting when provider is omitted" do
      response = call_tool(
        repo: repository.slug,
        title: "Default provider job",
        description: "No override."
      )

      proposal = chat_session.proposals.find_by!(title: "Default provider job")
      payload = response_payload(response)
      expect(response[:result][:isError]).to be_falsey
      expect(proposal.provider_setting).to eq("default")
      expect(payload[:provider_setting]).to eq("default")
    end

    it "treats an explicit default provider like an omitted one" do
      response = call_tool(
        repo: repository.slug,
        title: "Explicit default job",
        description: "Same as omitted.",
        provider: "default"
      )

      proposal = chat_session.proposals.find_by!(title: "Explicit default job")
      payload = response_payload(response)
      expect(response[:result][:isError]).to be_falsey
      expect(proposal.provider_setting).to eq("default")
      expect(payload[:provider_setting]).to eq("default")
    end

    it "persists a provider override" do
      response = call_tool(
        repo: repository.slug,
        title: "Codex-pinned job",
        description: "Pin the implementation to Codex.",
        provider: "codex"
      )

      proposal = chat_session.proposals.find_by!(title: "Codex-pinned job")
      payload = response_payload(response)
      expect(response[:result][:isError]).to be_falsey
      expect(proposal.provider_setting).to eq("codex")
      expect(payload[:provider_setting]).to eq("codex")
    end

    it "rejects an unknown provider and creates no proposal" do
      response = call_tool(
        repo: repository.slug,
        title: "Unknown provider job",
        description: "This should not pass.",
        provider: "nope"
      )

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("unknown provider")
      expect(chat_session.proposals.find_by(title: "Unknown provider job")).to be_nil
    end
  end

  it "checks stage names against the unfiled upstream repository, even if the downstream has that stage" do
    upstream_repo = Factories.repository(user: user, owner: "acme", name: "api")
    chat_session.proposals.create!(repository: upstream_repo, slug: "release", title: "Release", body: "Ship.")
    stub_deployment_stage("production")
    stage = SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(upstream_repo).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )

    response = call_tool(
      repo: repository.slug, title: "Consume", description: "Wait for production.",
      dependency_requirements: [
        { proposal_slug: "release", satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production" }
      ]
    )

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("not configured for the upstream repository")
    expect(chat_session.proposals.count).to eq(1)
  end

  it "accepts an already failed Job by slug only for cleanup" do
    failed = Factories.job_record(user: user, repository: repository, state: "closed", closure_reason: "cancelled")
    chat_session.proposals.create!(slug: "failed", title: "Build", body: "Build.", job: failed, state: "confirmed")
    response = call_tool(
      repo: repository.slug, title: "Cleanup", description: "Clean up.",
      dependency_requirements: [ { proposal_slug: "failed", satisfaction_mode: "closed" } ]
    )
    expect(response.dig(:result, :isError)).to be_falsey
    card = chat_session.proposals.find_by!(title: "Cleanup")
    ChatProposalFiler.new(user: user, repository: repository).file!([ card ])
    expect(card.reload.job.dependencies.sole).to be_execution_dependency_satisfied
  end
end
