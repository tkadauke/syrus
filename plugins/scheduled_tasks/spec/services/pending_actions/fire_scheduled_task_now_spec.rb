require "rails_helper"

RSpec.describe PendingActions::FireScheduledTaskNow do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repository) }

  describe "#presentation_label" do
    it "labels the action by scheduled_task_id" do
      action = ChatPendingAction.new(action: "fire_scheduled_task_now", payload: { "scheduled_task_id" => 42 })

      expect(described_class.new(action).presentation_label).to eq("Fire scheduled task #42")
    end
  end

  describe "#execute" do
    let(:task) do
      ScheduledTasks::Task.create!(user:, repository:, name: "Scheduled run", kind: "cron",
        cron_expression: "0 * * * *", prompt: "Run checks")
    end
    let(:action) do
      chat.pending_actions.create!(action: "fire_scheduled_task_now", payload: { "scheduled_task_id" => task.id })
    end
    let(:command) { described_class.new(action) }

    it "persists a fired outcome and returns the created Job for the pending-action result" do
      job = command.execute
      expect(job).to eq(task.jobs.sole)

      expect(action.reload.payload.fetch("fire_outcome")).to eq("fired" => true, "job_id" => job.id)
      expect(command.tool_card_outcome).to eq(fired: true, job_id: job.id)
    end

    it "persists the reason when a confirmed fire is skipped" do
      freeze_time do
        task.record_fire!
        expect(command.execute).to be_nil
      end
      expect(task.jobs).to be_empty

      expect(action.reload.payload.fetch("fire_outcome")).to eq("fired" => false, "reason" => "already_fired_window")
      expect(command.tool_card_outcome).to eq(fired: false, reason: "already_fired_window")
    end
  end

  describe "presentation" do
    it "exposes the persisted Job to the live card serializer" do
      job = Factories.job(repository: repository, user: user, issue_title: "Scheduled run")
      action = chat.pending_actions.create!(
        action: "fire_scheduled_task_now",
        state: "confirmed",
        payload: { "scheduled_task_id" => 42, "fire_outcome" => { "fired" => true, "job_id" => job.id } },
        result: job
      )
      message = chat.messages.create!(role: "tool_use", tool_name: "fire_scheduled_task_now", pending_action: action, content: {})

      pending_action = App::ChatMessagePayload.messages([ message ], repository: repository).sole.fetch(:pending_action)

      # A terminal card is the slim historical record plus its outcome; the
      # card derives the Job link from the outcome's job_id.
      expect(pending_action).to include(outcome: { fired: true, job_id: job.id })
      expect(pending_action).not_to include(:resource_url)
    end
  end
end
