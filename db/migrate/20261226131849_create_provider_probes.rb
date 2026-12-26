class CreateProviderProbes < ActiveRecord::Migration[8.1]
  def change
    create_table :provider_probes do |t|
      t.references :user, null: false, foreign_key: true
      t.string :provider, null: false
      t.string :worker_os, null: false
      t.string :state, null: false, default: "queued"
      t.string :result_code
      t.string :provider_error_code
      t.json :details
      t.datetime :started_at
      t.datetime :finished_at

      t.timestamps
    end

    add_index :provider_probes, [ :user_id, :created_at ]
  end
end
