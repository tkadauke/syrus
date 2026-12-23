class CreateRuntimeRelayTables < ActiveRecord::Migration[8.1]
  def up
    create_table :runtime_relay_daemons, if_not_exists: true do |t|
      t.string :worker_key, limit: 128, null: false
      t.string :hostname
      t.string :connection_id, limit: 64
      t.string :hub_host
      t.integer :protocol_version
      t.json :capabilities
      t.json :handlers
      t.json :sessions
      t.datetime :connected_at
      t.datetime :last_seen_at
      t.datetime :disconnected_at
      t.datetime :revoked_at
      t.timestamps
    end
    add_index :runtime_relay_daemons, :worker_key, unique: true, if_not_exists: true

    create_table :runtime_relay_calls, if_not_exists: true do |t|
      t.string :call_id, limit: 64, null: false
      t.string :worker_key, limit: 128, null: false
      t.string :session_ref
      t.string :handler_key, limit: 128, null: false
      t.string :method_name, limit: 128, null: false
      t.string :state, limit: 16, null: false, default: "pending"
      t.json :params
      t.json :result
      t.json :error
      t.datetime :deadline_at, null: false
      t.datetime :dispatched_at
      t.datetime :completed_at
      t.timestamps
    end
    add_index :runtime_relay_calls, :call_id, unique: true, if_not_exists: true
    add_index :runtime_relay_calls, [ :worker_key, :state ], if_not_exists: true
    add_index :runtime_relay_calls, :deadline_at, if_not_exists: true

    create_table :runtime_relay_chunks, if_not_exists: true do |t|
      # "<worker_key>/<session_ref>": up to 128 + 1 + 255 bytes.
      t.string :session_ref, limit: 512, null: false
      t.string :stream, limit: 32, null: false, default: "log"
      t.bigint :seq, null: false
      t.string :encoding, limit: 8, null: false, default: "text"
      t.text :data, limit: 16_777_215 # MEDIUMTEXT: base64 of a max bytes payload exceeds MySQL TEXT
      t.datetime :created_at, null: false
    end
    add_index :runtime_relay_chunks, [ :session_ref, :seq ], unique: true, if_not_exists: true
  end

  def down
    drop_table :runtime_relay_chunks, if_exists: true
    drop_table :runtime_relay_calls, if_exists: true
    drop_table :runtime_relay_daemons, if_exists: true
  end
end
