class CreateThemeActionReceipts < ActiveRecord::Migration[8.1]
  def change
    create_table :theme_action_receipts, if_not_exists: true do |t|
      t.string :submission_digest, limit: 64, null: false
      t.timestamps
    end
    add_index :theme_action_receipts, :submission_digest, unique: true, if_not_exists: true
  end
end
