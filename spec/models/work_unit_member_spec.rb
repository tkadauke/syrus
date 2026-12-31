require "rails_helper"

RSpec.describe WorkUnitMember do
  def work_unit
    @work_unit ||= begin
      intent = WorkIntent.create!(kind: "initial", state: "requested", scope_type: "job", scope_id: 123)
      WorkUnit.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)
    end
  end

  it "captures an immutable job membership role for a work unit" do
    job = Factories.job_record
    member = described_class.create!(work_unit: work_unit, job: job, role: "primary")

    duplicate = described_class.new(work_unit: work_unit, job: job, role: "primary")

    expect(member).to be_persisted
    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:job_id]).to be_present
  end

  it "touches the WorkUnit and invalidates the member Job when membership changes", :app_events do
    job = Factories.job_record
    work_unit.update_column(:updated_at, 1.day.ago)
    previous_updated_at = work_unit.updated_at
    allow(ActionCable.server).to receive(:broadcast)

    member = described_class.create!(work_unit:, job:, role: "primary")

    expect(work_unit.reload.updated_at).to be > previous_updated_at
    expect(ActionCable.server).to have_received(:broadcast).with(
      JobChannel.stream_name(job.id),
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => job.id,
        "changed" => [ "workflow.membership_created" ]
      )
    )

    member.destroy!
    expect(ActionCable.server).to have_received(:broadcast).with(
      JobChannel.stream_name(job.id),
      hash_including("changed" => [ "workflow.membership_destroyed" ])
    )
  end
end
