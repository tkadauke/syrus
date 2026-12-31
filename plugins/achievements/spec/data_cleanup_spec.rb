require "rails_helper"

RSpec.describe Achievements::DataCleanup do
  # Cleanup is installed once the plugin has been enabled on this instance
  # (`ever_enabled`); a never-enabled plugin has no rows to clean.
  before do
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: true, disableable: true)
    Syrus::Installer.sync!
  end

  it "removes a destroyed user's unlocks and acknowledgments but keeps instance unlocks" do
    user = Factories.user
    other = Factories.user
    user_unlock, = Achievements::Unlock.record!("honor.initium", user_id: user.id)
    instance_unlock, = Achievements::Unlock.record!("honor.sine_macula")
    instance_unlock.acknowledge!(user.id)
    instance_unlock.acknowledge!(other.id)

    complete_memory_offboarding!(user)

    expect(Achievements::Unlock.exists?(user_unlock.id)).to be(false)
    expect(Achievements::Unlock.exists?(instance_unlock.id)).to be(true)
    expect(instance_unlock.acknowledgments.pluck(:user_id)).to eq([ other.id ])
  end

  it "removes a destroyed user's historical unlocks and replays but keeps historical instance unlocks" do
    user = Factories.user
    personal, = Achievements::Unlock.record!("honor.initium", user_id: user.id, award_source: "historical")
    instance, = Achievements::Unlock.record!("honor.genesis", award_source: "historical")
    reveals = Achievements::Reveals.new(user)
    reveals.replay!(personal.id)
    reveals.replay!(instance.id)
    expect(reveals.pending).to contain_exactly(personal, instance)

    complete_memory_offboarding!(user)

    expect(Achievements::Unlock.exists?(personal.id)).to be(false)
    expect(Achievements::Unlock.exists?(instance.id)).to be(true)
    expect(Achievements::Replay.where(user_id: user.id)).to be_empty
  end

  it "keeps an unlock and its evidence when the job subject is destroyed" do
    job = Factories.job
    unlock, = Achievements::Unlock.record!("honor.initium", user_id: Factories.user.id, subject: job, evidence: { "k" => 1 })

    job.destroy!

    expect(unlock.reload).to have_attributes(subject_type: "job", subject_id: job.id, evidence: { "k" => 1 })
  end

  it "still runs while the plugin is disabled" do
    PluginRecord.find_by!(name: "achievements").update!(enabled: false)
    Syrus::Installer.sync!
    user = Factories.user
    unlock, = Achievements::Unlock.record!("honor.initium", user_id: user.id)

    complete_memory_offboarding!(user)

    expect(Achievements::Unlock.exists?(unlock.id)).to be(false)
  end
end
