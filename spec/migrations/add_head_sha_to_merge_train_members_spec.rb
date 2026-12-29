require "rails_helper"
require Rails.root.join("db/migrate/20261229033836_add_head_sha_to_merge_train_members")

RSpec.describe AddHeadShaToMergeTrainMembers do
  it "can run twice and leaves legacy members without invented evidence" do
    job = Factories.job_record
    train = MergeTrain.create!(repository: job.repository, priority: job.priority, base_branch: "main")
    member = train.members.create!(job:, position: 0)
    2.times { described_class.new.migrate(:up) }
    expect(member.reload.head_sha).to be_nil
    member.update!(state: "ejected", head_sha: "a" * 40)
    expect(member.reload).to have_attributes(state: "ejected", head_sha: "a" * 40)
  end
end
