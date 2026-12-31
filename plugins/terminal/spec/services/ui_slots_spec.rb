require "rails_helper"

RSpec.describe Terminal::UiSlots do
  let_it_be(:user) { Factories.user(admin: true) }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job(user: user, repository: repo, issue_title: "Build terminal UI") }
  let_it_be(:workflow) { job.workflows.first }

  it "includes backend workflow workspace availability in the workflow action slot props" do
    workflow.update!(cleaned_up_at: Time.current)

    panels = described_class.ui_slots(slot: "job.workflow.actions", context: { job: job, user: user })
    availability = panels.find { |panel| panel[:id] == "terminal.open_workspace" }.dig(:props, :availability_by_workflow_id, workflow.id)

    expect(availability).to include(
      available: false,
      reason: Terminal::WorkspaceAvailability::CLEANED_UP_REASON,
      working_directory: WorkflowWorkspace.path_for(workflow).to_s
    )
  end

  it "does not offer terminal creation to non-admin users" do
    panels = described_class.ui_slots(slot: "job.workflow.actions", context: { job: job, user: Factories.user(admin: false) })

    expect(panels).to be_empty
  end
end
