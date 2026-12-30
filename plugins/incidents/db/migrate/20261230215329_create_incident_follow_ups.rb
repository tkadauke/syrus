class CreateIncidentFollowUps < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_follow_ups, if_not_exists: true do |t|
      t.references :incident, null: false
      t.references :work_link, index: { unique: true }
      t.references :chat_proposal, index: { unique: true }
      t.bigint :repository_id
      t.bigint :owner_user_id
      t.date :due_on
      t.string :disposition
      t.text :rationale
      t.json :author, null: false
      t.timestamps
    end
  end
end
