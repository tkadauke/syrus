class CreateProviderProbes < ActiveRecord::Migration[8.1]
  def change
    create_table :provider_probes, if_not_exists: true do |t|
      t.references :requested_by, null: false, foreign_key: false
      t.string :provider, null: false
      t.string :worker_os, null: false
      t.string :status, null: false, default: "queued"
      t.string :result
      t.string :result_code
      t.json :details
      t.datetime :started_at
      t.datetime :completed_at
      t.datetime :expires_at, null: false

      t.timestamps
    end

    add_index :provider_probes, %i[status expires_at], if_not_exists: true
  end
end
