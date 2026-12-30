require "rails_helper"

RSpec.describe Achievements::UiSlots do
  let(:user) { Factories.user }
  let(:job) { Factories.job(repository: Factories.repository(user: user)) }

  before { PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: true, disableable: true) }

  def slots(slot: "job.detail", context: { job: job, user: user }) = described_class.ui_slots(slot: slot, context: context)

  it "offers the reveal host only while a reveal is pending for this Job" do
    expect(slots).to eq([])

    unlock = Achievements::Unlock.record!("honor.initium", user_id: user.id, subject: job).first
    panel = slots.find { |entry| entry[:id] == "achievements.job_reveal" }
    expect(panel).to include(component: "achievements/JobReveal", props: { job_id: job.id })

    Achievements::Reveals.new(user).acknowledge!(unlock.id)
    expect(slots).to eq([])
  end

  it "ignores other slots, anonymous viewers, and a disabled plugin" do
    Achievements::Unlock.record!("honor.initium", user_id: user.id, subject: job)

    expect(slots(slot: "job.detail.tab")).to eq([])
    expect(slots(context: { job: job, user: nil })).to eq([])
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: false, disableable: true)
    expect(slots).to eq([])
  end

  it "contributes generic profile and instance panels with only host identifiers" do
    other = Factories.user

    profiles = slots(slot: "profile.detail", context: { profile_user: other, user: user })
    expect(profiles.select { |entry| entry[:id] == "achievements.profile_honors" }).to contain_exactly(
      a_hash_including(component: "achievements/ProfileHonors", props: { profile_user_id: other.id, owner: false })
    )

    panels = slots(slot: "instance.detail", context: { instance: { name: "Syrus" }, user: user })
    expect(panels.select { |entry| entry[:id] == "achievements.instance_annals" }).to contain_exactly(
      a_hash_including(component: "achievements/InstanceAnnals")
    )
  end
end
