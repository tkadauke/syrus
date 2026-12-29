class AddHeadShaToMergeTrainMembers < ActiveRecord::Migration[8.1]
  def change
    add_column :merge_train_members, :head_sha, :string, if_not_exists: true
  end
end
