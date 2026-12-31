require "rails_helper"

RSpec.describe AgentMemory::McpToolSet do
  let_it_be(:job) { Factories.job }

  before do
    PluginRecord.find_or_create_by!(name: "agent_memory").update!(enabled: true, disableable: true)
  end

  def context_for(role)
    McpToolContext.new(surface: :run, role: role, user: job.user, repository: job.repository)
  end

  def run_for_step(kind)
    Factories.job_with_run(user: job.user, repository: job.repository, step_attrs: { kind: }).runs.sole
  end

  def tool_names_for(role)
    described_class.tool_definitions(context: context_for(role)).map { |definition| definition[:name] }
  end

  it "keeps read-only memory tools visible to adversarial reviewers" do
    expect(tool_names_for(AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER)).to include(
      "read_memory",
      "search_memories",
      "list_memories"
    )
  end

  it "keeps read-only memory tools visible to visual reviewers" do
    expect(tool_names_for(AgentRole::WORKFLOW_VISUAL_REVIEWER)).to include(
      "read_memory",
      "search_memories",
      "list_memories"
    )
  end

  it "does not advertise mutating memory tools to reviewer roles" do
    [
      AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER,
      AgentRole::WORKFLOW_VISUAL_REVIEWER
    ].each do |role|
      expect(tool_names_for(role)).not_to include("write_memory", "delete_memory")
    end
  end

  it "advertises mutating memory tools to normal implementation runs" do
    expect(tool_names_for(AgentRole::WORKFLOW_IMPLEMENT)).to include("write_memory", "delete_memory")
  end

  it "withholds the tool set when the user selected another memory provider" do
    job.user.update!(memory_store_provider: "cognitum")

    expect(described_class.available_for_context?(context_for(AgentRole::WORKFLOW_IMPLEMENT))).to be(false)
  end

  it "rejects denied reviewer calls before dispatching write_memory" do
    run = run_for_step("adversarial_review")

    expect {
      response = described_class.new.handle(
        "write_memory",
        { "content" => "Review-only agents cannot persist this.", "kind" => "feedback" },
        { run: run }
      )

      expect(response).to be_error
      expect(tool_names_for(McpToolContext.from_run(run).role)).not_to include("write_memory")
    }.not_to change(AgentMemory::Entry, :count)
  end

  it "rejects denied reviewer calls before dispatching delete_memory" do
    memory = AgentMemory::Entry.create!(
      user: job.user,
      kind: "feedback",
      scope: "repository",
      scope_id: job.repository_id,
      content: "Keep this memory."
    )
    run = run_for_step("visual_review")

    response = described_class.new.handle("delete_memory", { "id" => memory.id }, { run: run })

    expect(response).to be_error
    expect(tool_names_for(McpToolContext.from_run(run).role)).not_to include("delete_memory")
    expect(memory.reload.deleted_at).to be_nil
  end
end
