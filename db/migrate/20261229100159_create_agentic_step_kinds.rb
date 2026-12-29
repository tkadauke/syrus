class CreateAgenticStepKinds < ActiveRecord::Migration[8.1]
  def change
    create_table :agentic_step_kinds, if_not_exists: true do |t|
      t.integer :version, null: false
      t.string :kind, null: false
      t.index [ :version, :kind ], unique: true
    end
  end
end
