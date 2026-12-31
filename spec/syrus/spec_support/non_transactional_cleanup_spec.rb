require "rails_helper"

RSpec.describe Syrus::SpecSupport::NonTransactionalCleanup do
  # Stands in for an example group: the cleanup keys its marks on the group.
  let(:group) { Object.new }

  def group_with(*transactional)
    Struct.new(:descendants).new(transactional.map { |flag| Struct.new(:use_transactional_tests).new(flag) })
  end

  it "is needed for a group when any of its groups turns transactional tests off" do
    expect(described_class.needed?(group_with(true, false))).to be(true)
    expect(described_class.needed?(group_with(true, true))).to be(false)
  end

  it "deletes the rows inserted after the group was marked and keeps the rows from before" do
    kept = Factories.user
    described_class.mark!(group)
    added = Factories.user
    repository = Factories.repository(user: added)

    described_class.clean!(group)

    expect(User.where(id: [ kept.id, added.id ]).pluck(:id)).to eq([ kept.id ])
    expect(Repository.exists?(repository.id)).to be(false)
  end

  # The leak that made a whole-table export fail in whichever file ran next:
  # a launched Workflow's WorkUnit and WorkIntent outlive the Workflow.
  it "removes the WorkUnit and WorkIntent a destroyed Workflow leaves behind" do
    described_class.mark!(group)
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: Factories.job_record)
    unit = workflow.work_unit
    workflow.job.repository.destroy!
    expect(WorkUnit.exists?(unit.id)).to be(true)

    described_class.clean!(group)

    expect(WorkUnit.exists?(unit.id)).to be(false)
    expect(WorkIntent.exists?(unit.work_intent_id)).to be(false)
  end

  it "keeps the registry rows the harness creates on demand" do
    described_class.mark!(group)
    record = PluginRecord.create!(name: "cleanup-spec-#{SecureRandom.hex(4)}")

    described_class.clean!(group)

    expect(PluginRecord.exists?(record.id)).to be(true)
  end

  it "does nothing for a group it never marked" do
    user = Factories.user

    expect(described_class.clean!(group)).to be_nil
    expect(User.exists?(user.id)).to be(true)
  end
end
